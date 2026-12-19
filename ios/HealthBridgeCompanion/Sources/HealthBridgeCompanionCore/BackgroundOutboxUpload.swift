import CryptoKit
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum ReceiverUploadRequestFactoryError: Error, Equatable, LocalizedError, Sendable {
    case emptyBearerToken

    public var errorDescription: String? {
        switch self {
        case .emptyBearerToken:
            "Bearer token is empty."
        }
    }
}

public enum ReceiverUploadRequestFactory {
    static func isBatchURL(_ url: URL) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(), ["http", "https"].contains(scheme),
              components.host?.isEmpty == false, components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil else { return false }
        let path = components.percentEncodedPath
        return path.hasSuffix("/v1/batches") || path.hasSuffix("/v1/batches/")
    }

    public static func makeJSONPostRequest(url: URL, bearerToken: String) throws -> URLRequest {
        let trimmedToken = bearerToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedToken.isEmpty else {
            throw ReceiverUploadRequestFactoryError.emptyBearerToken
        }

        guard isBatchURL(url) else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(trimmedToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return request
    }
}

public struct DeliveryTransportInput: Equatable, Sendable {
    public let item: FileOutboxItem
    public let persistedBytes: Data

    public init(item: FileOutboxItem) throws {
        try self.init(item: item, readPersistedBytes: { try Data(contentsOf: $0) })
    }

    init(
        item: FileOutboxItem,
        readPersistedBytes: (URL) throws -> Data
    ) throws {
        self.item = item
        persistedBytes = try readPersistedBytes(item.fileURL)
    }
}

public enum DeliveryTransportResult: CaseIterable, Equatable, Sendable {
    case collected
    case published
    case observed
    case committed
    case terminal
    case retryable
}

public protocol DeliveryTransport {
    @discardableResult
    func deliver(_ input: DeliveryTransportInput) throws -> DeliveryTransportResult
}

/// A file belongs to URLSession only after its ownership record was written
/// and its task resumed. A sibling failure cannot revoke that lease.
struct DirectUploadPublication {
    var resumed = Set<String>()
    var failures: [String: Error] = [:]
}

public struct DirectHTTPTransport: DeliveryTransport {
    public typealias Schedule = (BackgroundOutboxUploadPlan) throws -> Void

    private let receiverURL: URL
    private let bearerToken: String
    private let receiverGeneration: String
    private let receiverBindingID: String
    private let alreadyScheduledItemIDs: Set<String>
    private let schedule: Schedule

    // Copies share one snapshot of the unproven FIFO. Once an item has
    // been leased, the caller needs a new snapshot to deliver another.
    private final class FIFOLease {
        let lock = NSLock()
        var claimed = false
    }
    private let lease = FIFOLease()

    public init(
        receiverURL: URL,
        bearerToken: String,
        receiverGeneration: String,
        receiverBindingID: String,
        alreadyScheduledItemIDs: Set<String>,
        schedule: @escaping Schedule
    ) {
        self.receiverURL = receiverURL
        self.bearerToken = bearerToken
        self.receiverGeneration = receiverGeneration
        self.receiverBindingID = receiverBindingID
        self.alreadyScheduledItemIDs = alreadyScheduledItemIDs
        self.schedule = schedule
    }

    @discardableResult
    public func deliver(_ input: DeliveryTransportInput) throws -> DeliveryTransportResult {
        guard alreadyScheduledItemIDs.isEmpty, lease.lock.withLock({
            guard !lease.claimed else { return false }
            lease.claimed = true
            return true
        }) else { return .collected }
        do {
            let publication = try publish([input.item])
            if let failure = publication.failures[input.item.id] { throw failure }
            return .published
        } catch {
            lease.lock.withLock { lease.claimed = false }
            throw error
        }
    }

    /// Items must already have passed the outbox dependency check.
    func publish(_ independent: [FileOutboxItem]) throws -> DirectUploadPublication {
        // Validate the shared request before any task can be resumed.
        let request = try ReceiverUploadRequestFactory.makeJSONPostRequest(url: receiverURL, bearerToken: bearerToken)
        var result = DirectUploadPublication()
        var owned = alreadyScheduledItemIDs
        for item in independent where !owned.contains(item.id) {
            guard owned.count < BackgroundOutboxUploadPlanner.defaultMaxTaskCount else { break }
            do {
                try schedule(BackgroundOutboxUploadPlanner.plan(
                    item, request: request, receiverGeneration: receiverGeneration, receiverBindingID: receiverBindingID
                ))
                owned.insert(item.id)
                result.resumed.insert(item.id)
            } catch {
                result.failures[item.id] = error
                if error is CancellationError { break }
            }
        }
        return result
    }
}

public enum BackgroundOutboxTaskDescriptorError: Error, Equatable, LocalizedError, Sendable {
    case unsafeItemID
    case unsafeReceiverGeneration
    case unsafeReceiverBindingID

    public var errorDescription: String? {
        switch self {
        case .unsafeItemID:
            "Outbox item ID is not safe for a background upload task descriptor."
        case .unsafeReceiverGeneration:
            "Receiver settings generation is not safe for a background upload task descriptor."
        case .unsafeReceiverBindingID:
            "Receiver binding ID is not safe for a background upload task descriptor."
        }
    }
}

public enum BackgroundOutboxTaskDescriptor {
    public static let prefix = "healthbridge.outbox."
    private static let separator = "@"

    public static func taskDescription(
        forItemID itemID: String,
        receiverGeneration: String,
        receiverBindingID: String
    ) throws -> String {
        guard isSafeItemID(itemID) else {
            throw BackgroundOutboxTaskDescriptorError.unsafeItemID
        }
        guard isSafeReceiverGeneration(receiverGeneration) else {
            throw BackgroundOutboxTaskDescriptorError.unsafeReceiverGeneration
        }
        guard isSafeReceiverBindingID(receiverBindingID) else {
            throw BackgroundOutboxTaskDescriptorError.unsafeReceiverBindingID
        }
        return prefix + receiverGeneration + separator + receiverBindingID + separator + itemID
    }

    public static func itemID(fromTaskDescription taskDescription: String?) -> String? {
        descriptor(fromTaskDescription: taskDescription)?.itemID
    }

    public static func receiverGeneration(fromTaskDescription taskDescription: String?) -> String? {
        descriptor(fromTaskDescription: taskDescription)?.receiverGeneration
    }

    public static func receiverBindingID(fromTaskDescription taskDescription: String?) -> String? {
        descriptor(fromTaskDescription: taskDescription)?.receiverBindingID
    }

    public static func descriptor(fromTaskDescription taskDescription: String?) -> (
        receiverGeneration: String,
        receiverBindingID: String,
        itemID: String
    )? {
        guard let taskDescription, taskDescription.hasPrefix(prefix) else {
            return nil
        }
        let body = String(taskDescription.dropFirst(prefix.count))
        let parts = body.split(separator: Character(separator), omittingEmptySubsequences: false)
        guard parts.count == 3 else {
            return nil
        }
        let receiverGeneration = String(parts[0])
        let receiverBindingID = String(parts[1])
        let itemID = String(parts[2])
        guard isSafeReceiverGeneration(receiverGeneration),
              isSafeReceiverBindingID(receiverBindingID),
              isSafeItemID(itemID) else {
            return nil
        }
        return (receiverGeneration, receiverBindingID, itemID)
    }

    private static func isSafeItemID(_ itemID: String) -> Bool {
        guard !itemID.isEmpty else { return false }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.")
        return itemID.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    private static func isSafeReceiverGeneration(_ receiverGeneration: String) -> Bool {
        guard !receiverGeneration.isEmpty else { return false }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-")
        return receiverGeneration.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    private static func isSafeReceiverBindingID(_ receiverBindingID: String) -> Bool {
        guard !receiverBindingID.isEmpty else { return false }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")
        return receiverBindingID.unicodeScalars.allSatisfy { allowed.contains($0) }
    }
}

public struct BackgroundOutboxUploadPlan: Equatable, Sendable {
    public let itemID: String
    public let receiverGeneration: String
    public let receiverBindingID: String
    public let fileURL: URL
    public let request: URLRequest
    public let taskDescription: String

    public init(
        itemID: String,
        receiverGeneration: String,
        receiverBindingID: String,
        fileURL: URL,
        request: URLRequest,
        taskDescription: String
    ) {
        self.itemID = itemID
        self.receiverGeneration = receiverGeneration
        self.receiverBindingID = receiverBindingID
        self.fileURL = fileURL
        self.request = request
        self.taskDescription = taskDescription
    }
}

public enum BackgroundOutboxUploadPlannerError: Error, Equatable, LocalizedError, Sendable {
    case invalidMaxTaskCount

    public var errorDescription: String? {
        switch self {
        case .invalidMaxTaskCount:
            "Background upload task cap must be greater than zero."
        }
    }
}

public enum BackgroundOutboxUploadPlanner {
    public static let defaultMaxTaskCount = 3

    public static func plan(
        pendingItems: [FileOutboxItem],
        receiverURL: URL,
        bearerToken: String,
        receiverGeneration: String,
        receiverBindingID: String,
        alreadyScheduledItemIDs: Set<String>,
        maxTaskCount: Int = defaultMaxTaskCount
    ) throws -> [BackgroundOutboxUploadPlan] {
        guard maxTaskCount > 0 else {
            throw BackgroundOutboxUploadPlannerError.invalidMaxTaskCount
        }
        guard alreadyScheduledItemIDs.isEmpty else { return [] }
        let request = try ReceiverUploadRequestFactory.makeJSONPostRequest(url: receiverURL, bearerToken: bearerToken)
        return try pendingItems.prefix(1).map {
            try plan($0, request: request, receiverGeneration: receiverGeneration, receiverBindingID: receiverBindingID)
        }
    }

    static func plan(
        _ item: FileOutboxItem, request: URLRequest, receiverGeneration: String, receiverBindingID: String
    ) throws -> BackgroundOutboxUploadPlan {
        try BackgroundOutboxUploadPlan(
            itemID: item.id,
            receiverGeneration: receiverGeneration,
            receiverBindingID: receiverBindingID,
            fileURL: item.fileURL,
            request: request,
            taskDescription: BackgroundOutboxTaskDescriptor.taskDescription(
                forItemID: item.id,
                receiverGeneration: receiverGeneration,
                receiverBindingID: receiverBindingID
            )
        )
    }
}

public struct BackgroundUploadTaskCompletion: Codable, Equatable, Sendable {
    public let statusCode: Int?
    public let hadTransportError: Bool
    // Only replay decisions from the validated contract. Older journals can
    // contain a status or conflict floor without proof of a Receiver response.
    private let countsMatched: Bool?
    private let verifiedSleepFloor: UInt64?
    private let submittedSleepEpoch: UInt64?

    // The delegate can journal while credentials are locked. Bind the exact
    // request to its owner without persisting a URL or an Authorization header.
    private let requestProof: Data?

    // Version-one journals can prove the receiver's counts matched without
    // proving where the POST went. Neither credit nor retry is safe.
    var isUnboundAcceptance: Bool { isAcceptedResponse && requestProof == nil }

    private static func proof(_ request: URLRequest?, taskDescription: String?) -> Data? {
        guard let taskDescription, let url = request?.url, request?.httpMethod == "POST",
              let authorization = request?.value(forHTTPHeaderField: "Authorization"),
              !authorization.isEmpty else { return nil }
        let message = Data("health-bridge/direct-callback/v1\0\(taskDescription)\0\(url.absoluteString)".utf8)
        return Data(HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: Data(authorization.utf8))))
    }

    func matches(_ owner: DirectUploadCompletionDescriptor, authority: ReceiverSettingsStore.DirectUploadSnapshot) -> Bool {
        guard let requestProof, owner.receiverGeneration == authority.generation,
              owner.receiverBindingID == authority.binding,
              let url = URL(string: authority.direct.receiverURLString),
              let request = try? ReceiverUploadRequestFactory.makeJSONPostRequest(
                  url: url, bearerToken: authority.direct.bearerToken
              ),
              let description = try? BackgroundOutboxTaskDescriptor.taskDescription(
                  forItemID: owner.itemID, receiverGeneration: authority.generation, receiverBindingID: authority.binding
              ) else { return false }
        return requestProof == Self.proof(request, taskDescription: description)
    }

    public var sleepMinimumResetEpoch: UInt64? {
        guard !hadTransportError, statusCode == 409, let floor = verifiedSleepFloor,
              ReceiverBatchExpectation.permitsSleepRecovery(floor: floor, submitted: submittedSleepEpoch)
        else { return nil }
        return floor
    }

    public var isAcceptedResponse: Bool {
        !hadTransportError && statusCode == 202 && countsMatched == true
    }

    public init(
        originalRequest: URLRequest?,
        currentRequest: URLRequest?,
        redirectCount: Int?,
        response: HTTPURLResponse?,
        responseBody: Data?,
        expectation: ReceiverBatchExpectation?,
        error: Error?,
        taskDescription: String? = nil
    ) {
        let originalProof = Self.proof(originalRequest, taskDescription: taskDescription)
        requestProof = originalProof == Self.proof(currentRequest, taskDescription: taskDescription) ? originalProof : nil
        statusCode = response?.statusCode
        hadTransportError = error != nil
        submittedSleepEpoch = statusCode == 409 ? expectation?.sleepResetEpoch : nil
        guard error == nil, redirectCount == 0,
              originalRequest?.httpMethod == "POST", currentRequest?.httpMethod == "POST",
              let url = originalRequest?.url, currentRequest?.url == url,
              let response, let responseBody, let expectation else {
            verifiedSleepFloor = nil
            countsMatched = false
            return
        }
        switch ReceiverClient.batchResponse(response, body: responseBody, expectedURL: url, expectation: expectation) {
        case .accepted:
            countsMatched = true
            verifiedSleepFloor = nil
        case .sleepConflict(let floor):
            countsMatched = false
            verifiedSleepFloor = floor
        case .rejected:
            countsMatched = false
            verifiedSleepFloor = nil
        }
    }
}

public struct DirectUploadCompletionDescriptor: Equatable, Sendable {
    public let itemID: String
    public let receiverGeneration: String
    public let receiverBindingID: String

    public init(
        itemID: String,
        receiverGeneration: String,
        receiverBindingID: String
    ) {
        self.itemID = itemID
        self.receiverGeneration = receiverGeneration
        self.receiverBindingID = receiverBindingID
    }
}

public enum DirectUploadFinalizationOutcome: Equatable, Sendable {
    case stale
    case recovered
    case retired
    case retained
}

public enum DirectUploadFinalizer {
    @MainActor
    public static func finishForSync(
        descriptor: DirectUploadCompletionDescriptor,
        completion: BackgroundUploadTaskCompletion,
        currentReceiverGeneration: String,
        currentReceiverBindingID: String?,
        validate: @MainActor () throws -> Void,
        recoverSleepBaseline: @MainActor (String, UInt64) async throws -> Void,
        retire: @MainActor (String, String) async throws -> Void
    ) async throws -> DirectUploadFinalizationOutcome {
        let outcome = finish(
            descriptor: descriptor, completion: completion,
            currentReceiverGeneration: currentReceiverGeneration,
            currentReceiverBindingID: currentReceiverBindingID,
            recoverSleepBaseline: { _, _ in }, retire: { _, _ in }
        )
        switch outcome {
        case .recovered:
            try validate()
            if let floor = completion.sleepMinimumResetEpoch {
                try await recoverSleepBaseline(descriptor.itemID, floor)
            }
            try validate()
        case .retired:
            try validate()
            try await retire(descriptor.itemID, descriptor.receiverBindingID)
            try validate()
        case .retained, .stale:
            break
        }
        return outcome
    }

    public static func finish(
        descriptor: DirectUploadCompletionDescriptor,
        completion: BackgroundUploadTaskCompletion,
        currentReceiverGeneration: String,
        currentReceiverBindingID: String?,
        recoverSleepBaseline: (String, UInt64) throws -> Void,
        retire: (String, String) throws -> Void
    ) rethrows -> DirectUploadFinalizationOutcome {
        guard descriptor.receiverGeneration == currentReceiverGeneration,
              descriptor.receiverBindingID == currentReceiverBindingID else {
            return .stale
        }

        if let minimumResetEpoch = completion.sleepMinimumResetEpoch,
           !completion.hadTransportError,
           completion.statusCode == 409 {
            try recoverSleepBaseline(descriptor.itemID, minimumResetEpoch)
            return .recovered
        }

        guard completion.isAcceptedResponse else {
            return .retained
        }
        try retire(descriptor.itemID, descriptor.receiverBindingID)
        return .retired
    }
}

public struct BackgroundUploadTaskOwnership: Codable, Equatable, Sendable {
    public let taskID: Int
    public let itemID: String
    public let receiverGeneration: String
    public let receiverBindingID: String
    // Keep the request evidence while in flight, including across a relaunch.
    let expectation: ReceiverBatchExpectation?
    public let completion: BackgroundUploadTaskCompletion?

    public init(
        taskID: Int,
        itemID: String,
        receiverGeneration: String,
        receiverBindingID: String,
        expectation: ReceiverBatchExpectation? = nil,
        completion: BackgroundUploadTaskCompletion? = nil
    ) {
        self.taskID = taskID
        self.itemID = itemID
        self.receiverGeneration = receiverGeneration
        self.receiverBindingID = receiverBindingID
        self.expectation = expectation
        self.completion = completion
    }

    fileprivate func recording(
        _ completion: BackgroundUploadTaskCompletion
    ) -> BackgroundUploadTaskOwnership {
        BackgroundUploadTaskOwnership(
            taskID: taskID,
            itemID: itemID,
            receiverGeneration: receiverGeneration,
            receiverBindingID: receiverBindingID,
            completion: completion
        )
    }
}

public enum BackgroundUploadTaskOwnershipStoreError: Error, Equatable {
    case duplicateTaskID
    case missingTaskID
    case invalidManifest
}

public final class FileBackgroundUploadTaskOwnershipStore: @unchecked Sendable {
    private struct Manifest: Codable {
        static let currentVersion = 1

        let version: Int
        var records: [BackgroundUploadTaskOwnership]
    }

    private let fileURL: URL
    private let fileManager: FileManager
    private let lock = NSLock()
    private var callbacks: [Int: BackgroundUploadTaskCompletion] = [:]
    var completionWriteProbe: ((Bool) throws -> Void)?
    private struct PendingRemoval {
        let owner: BackgroundUploadTaskOwnership
        let confirmed: @Sendable () -> Void
    }
    private var pendingRemovals: [Int: PendingRemoval] = [:]
    private var needsMetadataRepair = false
    var beforeRemovalVerification: (() throws -> Void)?

    public init(fileURL: URL, fileManager: FileManager = .default) throws {
        self.fileURL = fileURL
        self.fileManager = fileManager
        let directory = fileURL.deletingLastPathComponent()
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        try Self.applySensitiveFileAttributes(
            to: directory,
            permissions: 0o700,
            fileManager: fileManager
        )
        if fileManager.fileExists(atPath: fileURL.path) {
            try Self.applySensitiveFileAttributes(
                to: fileURL,
                permissions: 0o600,
                fileManager: fileManager
            )
        }
    }

    public func records() throws -> [BackgroundUploadTaskOwnership] {
        try reconcileRemovals()
    }

    // Keep event ownership even if both hardening and its verification read
    // fail. The next locked read can confirm the rename or retry the exact owner.
    func removeFinalized(_ owner: BackgroundUploadTaskOwnership, confirmed: @escaping @Sendable () -> Void) throws {
        guard owner.completion != nil else { throw BackgroundUploadTaskOwnershipStoreError.invalidManifest }
        _ = try reconcileRemovals(adding: PendingRemoval(owner: owner, confirmed: confirmed))
    }

    private func reconcileRemovals(adding request: PendingRemoval? = nil) throws -> [BackgroundUploadTaskOwnership] {
        var confirmed: [PendingRemoval] = []
        lock.lock()
        defer {
            lock.unlock()
            confirmed.forEach { $0.confirmed() }
        }
        if let request {
            let id = request.owner.taskID
            if let pending = pendingRemovals[id], pending.owner != request.owner {
                throw BackgroundUploadTaskOwnershipStoreError.duplicateTaskID
            }
            pendingRemovals[id] = request
        }
        var manifest = try loadManifest()
        if needsMetadataRepair, !manifest.records.isEmpty { try? hardenManifest() }
        for (id, pending) in pendingRemovals {
            if let index = manifest.records.firstIndex(where: { $0.taskID == id }) {
                guard manifest.records[index] == pending.owner else {
                    throw BackgroundUploadTaskOwnershipStoreError.invalidManifest
                }
                manifest.records.remove(at: index)
                try persistRemoval(manifest)
            }
            pendingRemovals[id] = nil
            confirmed.append(pending)
        }
        return manifest.records.sorted { $0.taskID < $1.taskID }
    }

    public func record(forTaskID taskID: Int) throws -> BackgroundUploadTaskOwnership? {
        try records().first { $0.taskID == taskID }
    }

    public func begin(_ record: BackgroundUploadTaskOwnership) throws {
        try mutate { manifest in
            guard pendingRemovals[record.taskID] == nil,
                  !manifest.records.contains(where: { $0.taskID == record.taskID }) else {
                throw BackgroundUploadTaskOwnershipStoreError.duplicateTaskID
            }
            manifest.records.append(record)
        }
    }

    public func recordCompletion(
        _ completion: BackgroundUploadTaskCompletion,
        forTaskID taskID: Int
    ) throws {
        lock.lock()
        defer { lock.unlock() }
        callbacks[taskID] = completion
        try flushCallbacksLocked()
    }

    func retryCompletions() throws {
        lock.lock()
        defer { lock.unlock() }
        try flushCallbacksLocked()
    }

    private func flushCallbacksLocked() throws {
        guard !callbacks.isEmpty else { return }
        var manifest = try loadManifest()
        for (taskID, completion) in callbacks {
            guard let index = manifest.records.firstIndex(where: { $0.taskID == taskID }) else { continue }
            manifest.records[index] = manifest.records[index].recording(completion)
        }
        try completionWriteProbe?(false)
        try persist(manifest)
        try completionWriteProbe?(true)
        callbacks.removeAll()
    }

    // Compare under the same lock as delegate writes. A late callback or a
    // reused task identifier invalidates the absence proof.
    func releaseAbsentOwner(_ owner: BackgroundUploadTaskOwnership) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        var manifest = try loadManifest()
        guard owner.completion == nil, callbacks[owner.taskID] == nil,
              let index = manifest.records.firstIndex(of: owner) else { return false }
        manifest.records.remove(at: index)
        try persistRemoval(manifest)
        return true
    }

    public func remove(taskID: Int) throws {
        lock.lock()
        defer { lock.unlock() }
        var manifest = try loadManifest()
        manifest.records.removeAll { $0.taskID == taskID }
        try persistRemoval(manifest)
    }

    private func persistRemoval(_ manifest: Manifest) throws {
        do {
            try persist(manifest)
        } catch {
            // A post-rename protection error must not strand the completed
            // event. Verify the entire surviving owner set under the lock.
            needsMetadataRepair = !manifest.records.isEmpty
            try beforeRemovalVerification?()
            guard try loadManifest().records == manifest.records else { throw error }
        }
    }

    private func mutate(_ update: (inout Manifest) throws -> Void) throws {
        lock.lock()
        defer { lock.unlock() }
        var manifest = try loadManifest()
        try update(&manifest)
        try persist(manifest)
    }

    private func loadManifest() throws -> Manifest {
        guard fileManager.fileExists(atPath: fileURL.path) else {
            return Manifest(version: Manifest.currentVersion, records: [])
        }
        let manifest = try JSONDecoder().decode(
            Manifest.self,
            from: Data(contentsOf: fileURL)
        )
        guard manifest.version == Manifest.currentVersion,
              Set(manifest.records.map(\.taskID)).count == manifest.records.count,
              manifest.records.allSatisfy({ $0.taskID >= 0 }) else {
            throw BackgroundUploadTaskOwnershipStoreError.invalidManifest
        }
        return manifest
    }

    private func persist(_ manifest: Manifest) throws {
        if manifest.records.isEmpty {
            if fileManager.fileExists(atPath: fileURL.path) {
                try fileManager.removeItem(at: fileURL)
            }
            return
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(manifest).write(to: fileURL, options: [.atomic])
        try hardenManifest()
    }

    private func hardenManifest() throws {
        try Self.applySensitiveFileAttributes(
            to: fileURL,
            permissions: 0o600,
            fileManager: fileManager
        )
        needsMetadataRepair = false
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
        try fileManager.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: url.path
        )
        #endif
    }
}

public enum BackgroundOutboxUploadCompletionPolicy {
    public static func shouldMarkUploaded(
        completion: BackgroundUploadTaskCompletion,
        taskReceiverGeneration: String?,
        currentReceiverGeneration: String,
        taskReceiverBindingID: String?,
        currentReceiverBindingID: String?
    ) -> Bool {
        guard taskReceiverGeneration == currentReceiverGeneration,
              let taskReceiverBindingID,
              taskReceiverBindingID == currentReceiverBindingID else {
            return false
        }
        return completion.isAcceptedResponse
    }
}

public final class BackgroundEventFinalizationCoordinator<ID: Hashable>: @unchecked Sendable {
    public struct State {
        public let pendingIDs: Set<ID>
        public let hasUnfinishedEventCycle: Bool
        public let generation: UInt64

        public var isIdle: Bool {
            pendingIDs.isEmpty && !hasUnfinishedEventCycle
        }
    }

    private let lock = NSLock()
    private var pendingIDs: Set<ID> = []
    private var finishingIDs: Set<ID>?
    private var completionHandlers: [() -> Void] = []
    private var generation: UInt64 = 0

    public init() {}

    public func setCompletionHandler(_ handler: @escaping () -> Void) -> (() -> Void)? {
        lock.lock()
        let joinsExistingCycle = !completionHandlers.isEmpty
        completionHandlers.append(handler)
        if !joinsExistingCycle {
            finishingIDs = nil
        }
        generation &+= 1
        let readyHandler = takeReadyHandlerLocked()
        lock.unlock()
        return readyHandler
    }

    public func begin(_ id: ID) {
        lock.lock()
        if pendingIDs.insert(id).inserted {
            generation &+= 1
        }
        lock.unlock()
    }

    public func complete(_ id: ID) -> (() -> Void)? {
        lock.lock()
        finishingIDs?.remove(id)
        if pendingIDs.remove(id) != nil {
            generation &+= 1
        }
        let readyHandler = takeReadyHandlerLocked()
        lock.unlock()
        return readyHandler
    }

    public func pendingIDsSnapshot() -> Set<ID> {
        lock.lock()
        let snapshot = pendingIDs
        lock.unlock()
        return snapshot
    }

    public func stateSnapshot() -> State {
        lock.lock()
        let state = State(
            pendingIDs: pendingIDs,
            hasUnfinishedEventCycle: !completionHandlers.isEmpty,
            generation: generation
        )
        lock.unlock()
        return state
    }

    public func markEventsFinished() -> (() -> Void)? {
        lock.lock()
        guard !completionHandlers.isEmpty else {
            finishingIDs = nil
            lock.unlock()
            return nil
        }
        if finishingIDs == nil { finishingIDs = pendingIDs }
        generation &+= 1
        let readyHandler = takeReadyHandlerLocked()
        lock.unlock()
        return readyHandler
    }

    private func takeReadyHandlerLocked() -> (() -> Void)? {
        guard finishingIDs?.isEmpty == true, !completionHandlers.isEmpty else {
            return nil
        }
        let readyHandlers = completionHandlers
        completionHandlers.removeAll()
        finishingIDs = nil
        generation &+= 1
        return {
            readyHandlers.forEach { $0() }
        }
    }
}
