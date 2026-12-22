#if os(iOS)
import Foundation
import UIKit

private final class BackgroundCompletionHandlerBox: @unchecked Sendable {
    private let completionHandler: () -> Void

    init(_ completionHandler: @escaping () -> Void) {
        self.completionHandler = completionHandler
    }

    func call() {
        completionHandler()
    }
}

struct BackgroundUploadCancellationResult: Equatable, Sendable {
    let cancelledCount: Int
    let fullyFinalized: Bool
}

final class BackgroundURLSessionOutboxUploader: NSObject, @unchecked Sendable, URLSessionTaskDelegate, URLSessionDataDelegate {
    static let shared = BackgroundURLSessionOutboxUploader()
    static let sessionIdentifier = HealthBridgeAppIdentity.backgroundUploadSessionIdentifier
    static let legacySessionIdentifiers = HealthBridgeAppIdentity.legacyBackgroundUploadSessionIdentifiers
    static let cancellationCompletionTimeout: TimeInterval = 5

    private let receiverSettingsStore: ReceiverSettingsStore
    private let acceptedTransferStore: LastAcceptedTransferObservationStore
    private let waitForRefillExpiry: @MainActor @Sendable (Duration) async throws -> Void

    init(
        receiverSettingsStore: ReceiverSettingsStore = ReceiverSettingsStore(),
        acceptedTransferStore: LastAcceptedTransferObservationStore = LastAcceptedTransferObservationStore(),
        taskOwnershipStore: FileBackgroundUploadTaskOwnershipStore? = nil,
        waitForRefillExpiry: @escaping @MainActor @Sendable (Duration) async throws -> Void = {
            try await Task.sleep(for: $0)
        }
    ) {
        self.receiverSettingsStore = receiverSettingsStore
        self.acceptedTransferStore = acceptedTransferStore
        self.waitForRefillExpiry = waitForRefillExpiry
        super.init()
        cachedOwnershipStore = taskOwnershipStore
    }

    private let stateLock = NSCondition()
    private let cancellationBarrier = AsyncCompletionBarrier<Int>()
    private let legacyCancellationBarrier = AsyncCompletionBarrier<Int>()
    private let eventFinalizationCoordinator = BackgroundEventFinalizationCoordinator<Int>()
    private let legacyEventFinalizationCoordinator = BackgroundEventFinalizationCoordinator<Int>()
    private var outboxDirectory: URL?
    private var responseBodiesByTaskID: [Int: Data] = [:]
    private var redirectCounts: [Int: Int] = [:]
    private var networkTimings: [Int: AutomaticSyncNetworkTiming] = [:]

    // Presentation only. Durable ownership and pending event IDs can outlive
    // a failed finalization, so neither is evidence of ongoing work.
    private var completingTaskIDs = Set<Int>()
    private var discardedTaskIDs = Set<Int>()
    // nil while admission is closed or cancellation is draining. A callback
    // on the delegate queue cannot register progress across either boundary.
    private var pendingRefills: [UUID: (binding: String, generation: String)]?
    private var disconnectSettlements = 0
    private var disconnectGeneration = UUID()
    // Capture before any suspension or deferred confirmation. A rejected
    // disconnect reopens admission only for work from the new generation.
    var refillGeneration: UUID? {
        stateLock.withLock { disconnectSettlements == 0 ? disconnectGeneration : nil }
    }
    @MainActor private var deferredRefill: (id: UUID, arm: UUID, expiry: Task<Void, Never>)? {
        didSet { oldValue?.expiry.cancel() }
    }

    @MainActor
    func uploadActivity(binding: String?, generation: String) -> (inFlight: Int, settling: Bool, heldReceipt: Bool) {
        guard let records = try? taskOwnershipStore?.records() else { return (0, false, false) }
        let held = records.contains { $0.receiverBindingID == binding && $0.completion?.isUnboundAcceptance == true }
        let current = records.filter { $0.receiverBindingID == binding && $0.receiverGeneration == generation }
        let received = eventFinalizationCoordinator.pendingIDsSnapshot()
        return stateLock.withLock {
            let active = current.filter {
                !completingTaskIDs.contains($0.taskID) && !received.contains($0.taskID) && $0.completion == nil
            }.count
            let finalizing = current.contains { completingTaskIDs.contains($0.taskID) || reconciling.contains($0.taskID) }
            let refilling = pendingRefills?.contains { id, scope in
                scope.binding == binding && scope.generation == generation && (id != deferredRefill?.id || received.isEmpty)
            } == true
            return (active, cancellationFlight == nil && (finalizing || refilling), held)
        }
    }

    private func beginRefillPresentation(_ descriptor: DirectUploadCompletionDescriptor, generation: UUID) -> UUID? {
        stateLock.withLock {
            guard disconnectSettlements == 0, disconnectGeneration == generation,
                  pendingRefills != nil else { return nil }
            let id = UUID()
            pendingRefills?[id] = (descriptor.receiverBindingID, descriptor.receiverGeneration)
            return id
        }
    }

    @MainActor
    private func endRefillPresentation(_ id: UUID) {
        // Only extend a still-valid refill. iOS may never deliver the finish
        // notification. Expiry affects the card, never the pending wake.
        if refillAfterEvents, deferredRefill == nil, stateLock.withLock({ pendingRefills?[id] != nil }) {
            // Successive wakes may defer the same refill ID. Each deadline
            // owns only its own wait, even if cancellation races with expiry.
            let arm = UUID()
            let expiry = Task { @MainActor [weak self, waitForRefillExpiry] in
                do { try await waitForRefillExpiry(.seconds(3)) } catch { return }
                guard let self, self.deferredRefill?.arm == arm else { return }
                self.deferredRefill = nil
                self.removeRefillPresentation(id)
            }
            deferredRefill = (id, arm, expiry)
        } else {
            removeRefillPresentation(id)
        }
    }

    @MainActor
    private func removeRefillPresentation(_ id: UUID) {
        if stateLock.withLock({ pendingRefills?.removeValue(forKey: id) != nil }) { flightChanged?(refillGeneration) }
    }

    @MainActor
    private func resetRefillPresentation() {
        deferredRefill = nil
        let enabled = automaticContinuationAdmissionIsOpen && cancellationFlight == nil
        let changed = stateLock.withLock {
            let hadRefills = pendingRefills?.isEmpty == false
            pendingRefills = enabled ? [:] : nil
            return hadRefills
        }
        if changed { flightChanged?(nil) }
    }

    private var cachedOwnershipStore: FileBackgroundUploadTaskOwnershipStore?
    private var openingOwnershipStore = false
    private var taskOwnershipStore: FileBackgroundUploadTaskOwnershipStore? {
        stateLock.lock()
        if cachedOwnershipStore == nil && !openingOwnershipStore {
            openingOwnershipStore = true
            stateLock.unlock()
            #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
            beforeOwnershipStoreOpen?()
            #endif
            let store = Self.defaultTaskOwnershipFileURL().flatMap { try? FileBackgroundUploadTaskOwnershipStore(fileURL: $0) }
            stateLock.lock()
            cachedOwnershipStore = store
            openingOwnershipStore = false
            stateLock.broadcast()
        } else {
            while openingOwnershipStore { stateLock.wait() }
        }
        defer { stateLock.unlock() }
        return cachedOwnershipStore
    }
    @MainActor private var cancellationFlight: (
        id: UUID,
        task: Task<BackgroundUploadCancellationResult, Never>
    )?
    @MainActor private var pendingCancellationFinalizationTaskIDs: Set<Int> = []
    @MainActor private var unverifiedRemovals: [Int: BackgroundUploadTaskOwnership] = [:]
    @MainActor private var legacyCancellationFlight: (
        id: UUID,
        task: Task<BackgroundUploadCancellationResult, Never>
    )?
    @MainActor private var pendingLegacyCancellationFinalizationTaskIDs: Set<Int> = []
    // Completion metadata is journaled by the delegate immediately. Defer only
    // the cursor/retirement mutation while the collector owns its FIFO snapshot.
    @MainActor
    final class CollectionBarrier {
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private var released = false

        func wait() async {
            guard !released else { return }
            await withCheckedContinuation { waiters.append($0) }
        }

        func release() {
            released = true
            for waiter in waiters { waiter.resume() }
            waiters.removeAll()
        }
    }

    @MainActor
    final class CollectionBarriers {
        var active: [Int: CollectionBarrier] = [:]

        func finalize(
            taskID: Int, completionMetadataPersisted: Bool,
            operation: @MainActor () async -> DirectUploadFinalizationOutcome?
        ) async -> DirectUploadFinalizationOutcome? {
            // Another wake can take the FIFO snapshot while this waiter is suspended.
            while let barrier = active[taskID] {
                await barrier.wait()
                if active[taskID] === barrier { active[taskID] = nil }
            }
            guard completionMetadataPersisted else { return nil }
            return await operation()
        }
    }

    @MainActor private lazy var collecting = CollectionBarriers()

    private struct LeaseSnapshotChanged: Error {}
    @MainActor private var settlementWaiters: [UUID: BoundedAsyncValueLatch<Void>] = [:]

    @MainActor
    private func notifySettlement() {
        for waiter in settlementWaiters.values { waiter.resolve(()) }
        settlementWaiters.removeAll()
    }

    @MainActor
    private func joinCompletions() async throws {
        while !reconciling.isEmpty || stateLock.withLock({ !completingTaskIDs.isEmpty }) {
            let id = UUID()
            let waiter = BoundedAsyncValueLatch<Void>()
            settlementWaiters[id] = waiter
            defer { settlementWaiters[id] = nil }
            guard await waiter.wait(timeout: Self.cancellationCompletionTimeout) != nil else { throw CancellationError() }
        }
    }

    // A rejected disconnect can confirm a prior removal while refreshing its
    // error state. Keep the whole request inside the no-refill interval.
    @MainActor
    func beginDisconnectSettlement() -> () -> Void {
        stateLock.withLock {
            disconnectSettlements += 1
            disconnectGeneration = UUID()
        }
        // Settling a receipt can release the system completion after this
        // request returns. Invalidate the wake's refill before that happens.
        refillAfterEventsGeneration = nil
        resetRefillPresentation()
        return { [self] in stateLock.withLock { disconnectSettlements -= 1 } }
    }

    @MainActor
    func settleReceiptsBeforeDisconnect(in outbox: FileOutbox) async throws {
        guard currentOutboxDirectory()?.standardizedFileURL.path == outbox.directoryURL.standardizedFileURL.path,
              let store = taskOwnershipStore else { return }
        guard try store.records().contains(where: { $0.completion?.isAcceptedResponse == true }) else { return }
        try await joinCompletions()
        await recoverPersistedTaskCompletions()
    }

    // Retry only before attaching the collection barrier. A callback racing
    // enumeration can therefore finish without waiting on this collector.
    @MainActor
    func retainCollectingUploads(
        outbox: FileOutbox, receiverGeneration: String?, receiverBindingID: String?,
        barrier: CollectionBarrier,
        isCurrent: @MainActor () -> Bool = { true }
    ) async throws -> Set<String>? {
        guard let store = taskOwnershipStore else { throw CancellationError() }
        guard try !store.records().isEmpty else { return nil }
        let scope = try receiverSettingsStore.directUploadSnapshot()
        guard scope?.generation == receiverGeneration, scope?.binding == receiverBindingID else { throw CancellationError() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(Self.cancellationCompletionTimeout))
        while true {
            try Task.checkCancellation()
            try await joinCompletions()
            guard isCurrent(), try receiverSettingsStore.directUploadSnapshot() == scope else { throw CancellationError() }
            guard try !store.records().isEmpty else { return nil }
            guard currentOutboxDirectory()?.standardizedFileURL.path == outbox.directoryURL.standardizedFileURL.path
            else { throw CancellationError() }
            do {
                return try await reconcileLeases(outbox: outbox, store: store, scope: scope, barrier: barrier, isCurrent: isCurrent)
            } catch is LeaseSnapshotChanged {
                guard ContinuousClock.now < deadline else { throw CancellationError() }
            }
        }
    }

    @MainActor
    private func reconcileLeases(
        outbox: FileOutbox, store: FileBackgroundUploadTaskOwnershipStore,
        scope: ReceiverSettingsStore.DirectUploadSnapshot?, barrier: CollectionBarrier,
        isCurrent: @MainActor () -> Bool
    ) async throws -> Set<String> {
        await recoverPersistedTaskCompletions()
        let before = eventFinalizationCoordinator.stateSnapshot()
        guard before.pendingIDs.isEmpty else {
            if stateLock.withLock({ !completingTaskIDs.isEmpty }) { throw LeaseSnapshotChanged() }
            throw CancellationError()
        }
        guard let first = await tasks(in: session), await drainSessionDelegateQueue() else { throw CancellationError() }
        #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        await betweenLeaseSnapshots?()
        #endif
        guard let tasks = await tasks(in: session), await drainSessionDelegateQueue(),
              cancellationFlight == nil, legacyCancellationFlight == nil,
              pendingCancellationFinalizationTaskIDs.isEmpty,
              pendingLegacyCancellationFinalizationTaskIDs.isEmpty,
              legacyEventFinalizationCoordinator.stateSnapshot().isIdle,
              try receiverSettingsStore.directUploadSnapshot() == scope else { throw CancellationError() }
        try Task.checkCancellation()
        let records = try store.records()
        let taskIDs = Set(tasks.map(\.taskIdentifier))
        guard taskIDs == Set(first.map(\.taskIdentifier)), reconciling.isEmpty,
              before.generation == eventFinalizationCoordinator.stateSnapshot().generation,
              !stateLock.withLock({ !completingTaskIDs.isEmpty }) else { throw LeaseSnapshotChanged() }
        // A receipt owns a queue position, not a URLSession task. Never
        // attach it to a live task that happens to reuse its identifier.
        let receipts = records.filter { $0.completion?.isUnboundAcceptance == true }
        let heldIDs = Set(receipts.map(\.itemID))
        guard records.allSatisfy({ owner in
            if owner.completion?.isUnboundAcceptance == true {
                return owner.receiverBindingID == scope?.binding
            }
            return owner.completion == nil && taskIDs.contains(owner.taskID)
        })
        else { throw CancellationError() }
        let pending = try outbox.pendingItems()
        var retained = Set<String>()
        var invalid: [URLSessionTask] = []
        var suspended: [URLSessionTask] = []
        // Prefer an already-running task if a stale duplicate was inherited.
        for task in tasks.sorted(by: { $0.state == .running && $1.state != .running }) {
            guard task.state == .running || task.state == .suspended else { throw LeaseSnapshotChanged() }
            guard let scope, let owner = records.first(where: { $0.taskID == task.taskIdentifier }),
                  owner.receiverBindingID == scope.binding, owner.receiverGeneration == scope.generation,
                  let descriptor = BackgroundOutboxTaskDescriptor.descriptor(fromTaskDescription: task.taskDescription),
                  descriptor.itemID == owner.itemID, descriptor.receiverBindingID == scope.binding,
                  descriptor.receiverGeneration == scope.generation,
                  let item = pending.first(where: { $0.id == owner.itemID && $0.receiverIdentity == scope.binding }),
                  !heldIDs.contains(owner.itemID), !retained.contains(owner.itemID) else {
                invalid.append(task)
                continue
            }
            // A running daemon task needs the same request and immutable
            // payload proof as a task restored before its first resume.
            let payload = try outbox.payloadForDirectLease(item, generation: scope.generation)
            let expected = try ReceiverBatchExpectation(payload: payload)
            guard let request = task.originalRequest, request.httpMethod == "POST",
                  request.url?.absoluteString == scope.direct.receiverURLString,
                  request.value(forHTTPHeaderField: "Authorization") == "Bearer " + scope.direct.bearerToken,
                  task.currentRequest?.url == request.url, task.currentRequest?.httpMethod == "POST",
                  task.currentRequest?.value(forHTTPHeaderField: "Authorization") == request.value(forHTTPHeaderField: "Authorization"),
                  owner.expectation == expected else {
                invalid.append(task)
                continue
            }
            if task.state == .suspended { suspended.append(task) }
            retained.insert(owner.itemID)
        }
        try Task.checkCancellation()
        try outbox.requireUploadAdmission()
        guard isCurrent(), try receiverSettingsStore.directUploadSnapshot() == scope else { throw CancellationError() }
        guard before.generation == eventFinalizationCoordinator.stateSnapshot().generation,
              try store.records() == records else { throw LeaseSnapshotChanged() }
        // A cancelled invalid descriptor must never charge its claimed
        // file with a network failure. Keep its ledger until the session
        // confirms absence, even if the process stops during cancellation.
        let discarded = Set(invalid.map(\.taskIdentifier))
        guard stateLock.withLock({
            guard completingTaskIDs.isEmpty else { return false }
            discardedTaskIDs.formUnion(discarded)
            return true
        }) else { throw LeaseSnapshotChanged() }
        for task in invalid {
            task.cancel()
            leasedTaskIDs.remove(task.taskIdentifier)
        }
        for task in tasks where !invalid.contains(task) {
            collecting.active[task.taskIdentifier] = barrier
            leasedTaskIDs.insert(task.taskIdentifier)
        }
        for task in suspended { task.resume() }
        if !discarded.isEmpty {
            guard await drainSessionDelegateQueue(), let remaining = await self.tasks(in: session),
                  discarded.isDisjoint(with: remaining.map(\.taskIdentifier)) else { throw CancellationError() }
            for owner in records where discarded.contains(owner.taskID) && owner.completion == nil {
                guard try store.releaseAbsentOwner(owner) else { throw CancellationError() }
            }
        }
        return retained
    }

    @MainActor var exclusiveTransfer = false
    // Always refresh presentation. Only the epoch that observed the work
    // may use an idle transition to start another collection.
    @MainActor var flightChanged: ((UUID?) -> Void)?
    #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
    @MainActor var beforeAcceptedWorkNotification: (() -> Void)?
    #endif

    // Notification is advisory. A locked or replaced connection must not undo
    // completed retirement or keep the URLSession completion barrier open.
    @MainActor
    private func notifyAcceptedWork(
        _ descriptor: DirectUploadCompletionDescriptor, authority: ReceiverSettingsStore.DirectUploadSnapshot
    ) {
        guard automaticContinuationAdmissionIsOpen else { return }
        #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        beforeAcceptedWorkNotification?()
        #endif
        guard automaticContinuationAdmissionIsOpen,
              (try? receiverSettingsStore.directUploadSnapshot()) == authority else { return }
        acceptedWorkChanged?(descriptor)
    }

    @MainActor var acceptedWorkChanged: ((DirectUploadCompletionDescriptor) -> Void)?
    private let callbackGate = AsyncExclusiveAccessGate()
    @MainActor private var leasedTaskIDs = Set<Int>()
    @MainActor private var reconciling = Set<Int>()

    @MainActor private(set) var automaticContinuationAdmissionIsOpen = false
    @MainActor private var refillAfterEventsGeneration: UUID?
    @MainActor var refillAfterEvents: Bool { refillAfterEventsGeneration != nil }

    @MainActor
    func setAutomaticContinuationAdmissionOpen(_ isOpen: Bool) {
        let changed = automaticContinuationAdmissionIsOpen != isOpen
        automaticContinuationAdmissionIsOpen = isOpen
        if !isOpen { refillAfterEventsGeneration = nil }
        if changed { resetRefillPresentation() }
    }

    @MainActor
    func heldReceiptIDs(binding: String) throws -> Set<String> {
        guard let taskOwnershipStore else { throw CancellationError() }
        return Set(try taskOwnershipStore.records().compactMap { owner in
            guard owner.receiverBindingID == binding, owner.completion?.isUnboundAcceptance == true else { return nil }
            return owner.itemID
        })
    }

    @MainActor
    func hasRetainedTaskOwnership(
        itemID: String,
        receiverGeneration: String,
        receiverBindingID: String
    ) -> Bool {
        guard let taskOwnershipStore,
              let records = try? taskOwnershipStore.records() else {
            return true
        }
        return records.contains { record in
            record.itemID == itemID
                && record.receiverGeneration == receiverGeneration
                && record.receiverBindingID == receiverBindingID
        }
    }

    private let sessionDelegateQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "dev.example.HealthBridgeCompanion.background-upload-delegate"
        queue.maxConcurrentOperationCount = 1
        return queue
    }()

    #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
    var beforeOwnershipStoreOpen: (@Sendable () -> Void)?
    var ownershipStoreForTesting: FileBackgroundUploadTaskOwnershipStore? { taskOwnershipStore }
    @MainActor var betweenLeaseSnapshots: (() async -> Void)?
    @MainActor var afterEnumeration: (() async throws -> Void)?
    @MainActor var beforeResume: (() throws -> Void)?
    var testConfiguration: URLSessionConfiguration?
    private var restoredTasks: [URLSessionTask] = []
    // Create tasks without the in-process lease set to model a cold launch.
    func restoredTaskForTesting(_ plan: BackgroundOutboxUploadPlan) -> URLSessionUploadTask {
        rememberOutboxDirectory(plan.fileURL.deletingLastPathComponent())
        let task = session.uploadTask(with: plan.request, fromFile: plan.fileURL)
        task.taskDescription = plan.taskDescription
        // An ephemeral session omits tasks which have never been resumed.
        // Model a restored daemon task that is visible but still suspended.
        restoredTasks.append(task)
        return task
    }
    @MainActor var testCapabilitySession: URLSession?
    @MainActor var refillExpiry: Task<Void, Never>? { deferredRefill?.expiry }

    @MainActor
    func retainUnfinishedCancellationForTesting(taskID: Int) {
        pendingCancellationFinalizationTaskIDs.insert(taskID)
    }
    #endif

    @MainActor
    private var capabilityClient: ReceiverClient {
        #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        if let testCapabilitySession { return ReceiverClient(session: testCapabilitySession) }
        #endif
        return ReceiverClient()
    }

    private lazy var session: URLSession = {
        #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        if let testConfiguration {
            return URLSession(configuration: testConfiguration, delegate: self, delegateQueue: sessionDelegateQueue)
        }
        #endif
        let configuration = URLSessionConfiguration.background(withIdentifier: Self.sessionIdentifier)
        configuration.sessionSendsLaunchEvents = true
        configuration.waitsForConnectivity = true
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        return URLSession(
            configuration: configuration,
            delegate: self,
            delegateQueue: sessionDelegateQueue
        )
    }()

    private lazy var legacyCancellationSession: URLSession = {
        guard let identifier = Self.legacySessionIdentifiers.first else {
            preconditionFailure("A legacy background upload identifier is required")
        }
        let configuration = URLSessionConfiguration.background(withIdentifier: identifier)
        configuration.sessionSendsLaunchEvents = true
        configuration.waitsForConnectivity = false
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        return URLSession(
            configuration: configuration,
            delegate: self,
            delegateQueue: sessionDelegateQueue
        )
    }()

    @MainActor
    func schedulePendingUploads(
        outbox: FileOutbox,
        receiverURL: URL,
        bearerToken: String,
        receiverGeneration: String,
        receiverBindingID: String,
        collectionBarrier: CollectionBarrier? = nil,
        refillRequestGeneration: UUID? = nil,
        remainingRescans: Int = BackgroundOutboxUploadPlanner.defaultMaxTaskCount,
        allowCapabilityCheck: @MainActor () -> Bool = {
            UIApplication.shared.applicationState == .active
                || UIApplication.shared.backgroundTimeRemaining > ReceiverClient.healthCheckTimeout + 1
        },
        isUploadAllowed: @escaping @MainActor () -> Bool = { true }
    ) async throws -> DirectUploadPublication {
        try ReceiverSettingsStore.requireEnrolledBinding(receiverBindingID)
        rememberOutboxDirectory(outbox.directoryURL)
        // Each asynchronous phase must bind to the original request, including
        // its credential. No cached connection survives a suspension.
        func validateAuthority() throws {
            guard isUploadAllowed(), !Task.isCancelled else { throw CancellationError() }
            try outbox.requireUploadAdmission()
            guard !bearerToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ReceiverUploadRequestFactoryError.emptyBearerToken
            }
            guard let scope = try receiverSettingsStore.directUploadSnapshot(),
                  scope.generation == receiverGeneration, scope.binding == receiverBindingID,
                  scope.direct.receiverURLString == receiverURL.absoluteString,
                  scope.direct.bearerToken == bearerToken else { throw CancellationError() }
        }
        defer { flightChanged?(refillGeneration) }
        await recoverPersistedTaskCompletions(notify: false)
        try validateAuthority()
        try await outbox.prepareDirectQueue()
        try await outbox.prepareNutritionCompatibility(validate: validateAuthority)
        _ = try await directCursorFinalizer(outbox: outbox).finalizeDirectAcknowledgments(
            receiverBindingID: receiverBindingID,
            receiverGeneration: receiverGeneration,
            sleepStore: try FileSleepSyncManifestStore(
                fileURL: outbox.directoryURL.deletingLastPathComponent()
                    .appendingPathComponent("sleep-sync-manifest-v1.json")
            ),
            validate: validateAuthority
        )
        try validateAuthority()
        guard let taskOwnershipStore, let ownership = try? taskOwnershipStore.records() else { return DirectUploadPublication() }
        let retainedIDs = Set(ownership.map(\.taskID))
        let heldSleep: (store: FileSleepSyncManifestStore, revision: SleepSyncStorageRevision)?
        let live = ownership.filter { $0.completion == nil }
        // A callback can arrive between reads. Its file still fences
        // dependent work until the barrier opens but no longer uses a slot.
        let held = ownership.filter { owner in
            guard let collectionBarrier, collecting.active[owner.taskID] === collectionBarrier,
                  let completion = owner.completion,
                  completion.statusCode != 401, completion.statusCode != 403 else { return false }
            return owner.receiverGeneration == receiverGeneration && owner.receiverBindingID == receiverBindingID
        }
        // Pass file-backed receipt holds through the same dependency scan as
        // live leases. Missing files still require the separate Sleep proof.
        let receipts = ownership.filter {
            $0.receiverBindingID == receiverBindingID && $0.completion?.isUnboundAcceptance == true
        }
        let queuedIDs = receipts.isEmpty ? Set<String>() : Set(try outbox.pendingItems().map(\.id))
        let fileHolds = receipts.filter { queuedIDs.contains($0.itemID) }
        let heldIDs = Set((held + fileHolds).map(\.itemID))
        let completed = ownership.filter { $0.completion != nil && !held.contains($0) && !fileHolds.contains($0) }
        guard live.allSatisfy({ $0.receiverGeneration == receiverGeneration && $0.receiverBindingID == receiverBindingID })
            else { return DirectUploadPublication() }
        if let first = completed.first {
            let descriptor = DirectUploadCompletionDescriptor(
                itemID: first.itemID, receiverGeneration: receiverGeneration, receiverBindingID: receiverBindingID
            )
            guard completed.allSatisfy({ record in
                record.itemID == first.itemID && record.receiverGeneration == receiverGeneration
                    && record.receiverBindingID == receiverBindingID && record.completion?.isAcceptedResponse == true
            }) else { return DirectUploadPublication() }
            if try outbox.acceptedFinalizationHold(matching: (first.itemID, receiverBindingID))?.reason == .proofMissing {
                heldSleep = nil
            } else {
                guard let held = try await payloadlessSleepOwner(descriptor, outbox: outbox) else { return DirectUploadPublication() }
                heldSleep = held
            }
        } else {
            heldSleep = nil
        }
        func currentEventsAllowScheduling() -> Bool {
            guard refillRequestGeneration == nil || isUploadAllowed() else { return false }
            let state = eventFinalizationCoordinator.stateSnapshot()
            if state.pendingIDs.isEmpty {
                if let refillRequestGeneration, !state.isIdle { refillAfterEventsGeneration = refillRequestGeneration }
                return state.isIdle
            }
            return state.pendingIDs.isSubset(of: retainedIDs)
        }
        let enumerationRevision = try outbox.uploadRevision()
        guard cancellationFlight == nil,
              legacyCancellationFlight == nil,
              pendingCancellationFinalizationTaskIDs.isEmpty,
              pendingLegacyCancellationFinalizationTaskIDs.isEmpty,
              eventFinalizationCoordinator.pendingIDsSnapshot().isSubset(of: retainedIDs),
              legacyEventFinalizationCoordinator.pendingIDsSnapshot().isEmpty,
              let legacyTaskIDs = await currentLegacyTaskIDs(),
              legacyTaskIDs.isEmpty else {
            return DirectUploadPublication()
        }
        guard cancellationFlight == nil,
              legacyCancellationFlight == nil,
              pendingCancellationFinalizationTaskIDs.isEmpty,
              pendingLegacyCancellationFinalizationTaskIDs.isEmpty,
              currentEventsAllowScheduling(),
              legacyEventFinalizationCoordinator.stateSnapshot().isIdle else {
            return DirectUploadPublication()
        }
        try validateAuthority()
        guard try outbox.uploadRevision() == enumerationRevision else { throw CancellationError() }
        let allPending = try outbox.uploadablePendingItems(for: receiverBindingID)
        let hasNutrition = try outbox.containsPreparedNutrition(in: allPending)
        let discover = hasNutrition && collectionBarrier == nil && allowCapabilityCheck()
        let selectionRevision = try outbox.uploadRevision()
        let support = discover
            ? await capabilityClient.nutritionSupport(forBatchURL: receiverURL, bearerToken: bearerToken)
            : NutritionSupport.unknown
        if discover {
            try validateAuthority()
            guard try outbox.uploadRevision() == selectionRevision else { throw CancellationError() }
        }
        guard let scheduledItemIDs = await currentScheduledItemIDs() else {
            return DirectUploadPublication()
        }
        guard cancellationFlight == nil,
              legacyCancellationFlight == nil,
              pendingCancellationFinalizationTaskIDs.isEmpty,
              pendingLegacyCancellationFinalizationTaskIDs.isEmpty,
              currentEventsAllowScheduling(),
              legacyEventFinalizationCoordinator.stateSnapshot().isIdle else {
            return DirectUploadPublication()
        }
        guard isUploadAllowed(), !Task.isCancelled else { return DirectUploadPublication() }
        #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        try await afterEnumeration?()
        #endif
        try validateAuthority()
        let latest = try taskOwnershipStore.records()
        if latest != ownership, let collectionBarrier, remainingRescans > 0,
           latest.contains(where: { owner in
               owner.completion != nil && collecting.active[owner.taskID] === collectionBarrier
                   && live.contains { $0.taskID == owner.taskID }
           }) {
            // A callback crossed the session enumeration. Rebuild before
            // publishing anything, once per original live slot at most.
            return try await schedulePendingUploads(
                outbox: outbox, receiverURL: receiverURL, bearerToken: bearerToken,
                receiverGeneration: receiverGeneration, receiverBindingID: receiverBindingID,
                collectionBarrier: collectionBarrier, refillRequestGeneration: refillRequestGeneration,
                remainingRescans: remainingRescans - 1,
                allowCapabilityCheck: allowCapabilityCheck, isUploadAllowed: isUploadAllowed
            )
        }
        guard latest == ownership, scheduledItemIDs == Set(live.map(\.itemID)),
              live.count == scheduledItemIDs.count else { return DirectUploadPublication() }
        guard try outbox.uploadRevision() == selectionRevision,
              try outbox.uploadablePendingItems(for: receiverBindingID) == allPending else { throw CancellationError() }
        let pendingItems: [FileOutboxItem]
        let protected = Set(ownership.map(\.itemID))
        if discover {
            pendingItems = try outbox.nutritionCompatibleItems(
                for: receiverBindingID, support: support, protectedItemIDs: protected, directGeneration: receiverGeneration
            )
        } else if hasNutrition {
            // Use the read-only cursor/dependency selector during collection.
            // A pure dietary head waits for a fresh capability response.
            pendingItems = try outbox.preparedNutritionItems(
                for: receiverBindingID, support: .unknown, admittedItemIDs: Set(allPending.map(\.id)),
                protectedItemIDs: protected, mailbox: false
            )
        } else {
            pendingItems = allPending
        }
        guard !pendingItems.isEmpty else { return DirectUploadPublication() }
        if let first = completed.first {
            let preparedPending = try outbox.pendingItems()
            guard let scope = try receiverSettingsStore.directUploadSnapshot(),
                  scope.generation == receiverGeneration, scope.binding == receiverBindingID,
                  !preparedPending.contains(where: { $0.id == first.itemID }) else { return DirectUploadPublication() }
            if let heldSleep {
                guard try heldSleep.store.revisionForSync() == heldSleep.revision,
                      try outbox.acceptedFinalizationHold(matching: (first.itemID, receiverBindingID)) == nil else { return DirectUploadPublication() }
            } else {
                guard try outbox.acceptedFinalizationHold(matching: (first.itemID, receiverBindingID))?.reason == .proofMissing else { return DirectUploadPublication() }
            }
        }
        let independent = try outbox.directUploadWindow(
            pendingItems, generation: receiverGeneration, owned: scheduledItemIDs.union(heldIDs),
            limit: BackgroundOutboxUploadPlanner.defaultMaxTaskCount - live.count, beforeNutritionSelection: allPending
        )
        let holdsSleep = try !completed.isEmpty || outbox.acceptedFinalizationHold()?.reason == .proofMissing
        let admitted = try independent.filter { item in
            try !holdsSleep || outbox.preparedNutritionPayload(for: item)?.mayContainSleep == false
        }
        let publicationRevision = try outbox.uploadRevision()
        let directTransport = DirectHTTPTransport(
            receiverURL: receiverURL,
            bearerToken: bearerToken,
            receiverGeneration: receiverGeneration,
            receiverBindingID: receiverBindingID,
            alreadyScheduledItemIDs: scheduledItemIDs
        ) { plan in
            guard isUploadAllowed(), !Task.isCancelled else { throw CancellationError() }
            guard let item = admitted.first(where: { $0.id == plan.itemID }) else { throw CancellationError() }
            let fileRevision = try NutritionPayloadRevision(item.fileURL)
            let payload = try outbox.payloadForDirectLease(item, generation: plan.receiverGeneration)
            let expectation = try ReceiverBatchExpectation(payload: payload)
            let task = try self.makeUploadTask(plan, excluding: retainedIDs)
            task.taskDescription = plan.taskDescription
            let owner = BackgroundUploadTaskOwnership(
                taskID: task.taskIdentifier,
                itemID: plan.itemID,
                receiverGeneration: plan.receiverGeneration,
                receiverBindingID: plan.receiverBindingID,
                expectation: expectation
            )
            do {
                try taskOwnershipStore.begin(owner)
                try validateAuthority()
                guard try outbox.uploadRevision() == publicationRevision,
                      try NutritionPayloadRevision(item.fileURL) == fileRevision else { throw CancellationError() }
                #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
                try self.beforeResume?()
                #endif
            } catch {
                // A metadata failure can follow the atomic rename. This task
                // never resumed. Its cancellation is not a transport failure.
                task.taskDescription = nil
                _ = try? taskOwnershipStore.releaseAbsentOwner(owner)
                task.cancel()
                throw error
            }
            self.collecting.active[task.taskIdentifier] = collectionBarrier
            self.leasedTaskIDs.insert(task.taskIdentifier)
            task.resume()
            outbox.automaticSyncDiagnosticStore.updateStage(plan.itemID) { $0.stage = .owned }
            outbox.automaticSyncDiagnosticStore.noteResume(plan.itemID, file: plan.fileURL)
        }
        let publication = try directTransport.publish(admitted)
        outbox.noteDirectHandoff(publication.resumed, generation: receiverGeneration)
        return publication
    }

    @MainActor
    private func makeUploadTask(
        _ plan: BackgroundOutboxUploadPlan, excluding occupied: Set<Int>
    ) throws -> URLSessionUploadTask {
        // Task numbers can restart with a fresh session. Skip any still
        // journaled number without letting its cancellation replace a receipt.
        for _ in 0...occupied.count {
            let task = session.uploadTask(with: plan.request, fromFile: plan.fileURL)
            guard occupied.contains(task.taskIdentifier) else { return task }
            _ = stateLock.withLock { discardedTaskIDs.insert(task.taskIdentifier) }
            task.cancel()
        }
        throw BackgroundUploadTaskOwnershipStoreError.duplicateTaskID
    }

    @MainActor
    private func payloadlessSleepOwner(
        _ record: DirectUploadCompletionDescriptor, outbox: FileOutbox
    ) async throws -> (store: FileSleepSyncManifestStore, revision: SleepSyncStorageRevision)? {
        let store = try FileSleepSyncManifestStore(fileURL: outbox.directoryURL.deletingLastPathComponent()
            .appendingPathComponent("sleep-sync-manifest-v1.json"))
        let revision = try store.revisionForSync()
        guard let pending = try await store.loadPendingForSync(validate: {
            guard let scope = try self.receiverSettingsStore.directUploadSnapshot(),
                  scope.generation == record.receiverGeneration, scope.binding == record.receiverBindingID else { throw CancellationError() }
        }), try store.revisionForSync() == revision,
           pending.outboxItemID == record.itemID, pending.receiverBindingID == record.receiverBindingID,
           pending.connectionGeneration == record.receiverGeneration,
           pending.manifest.receiverSettingsGeneration == record.receiverGeneration,
           pending.rejectedMinimumResetEpoch == nil,
           try outbox.pendingItem(id: record.itemID) == nil,
           try outbox.acceptedFinalizationHold(matching: (record.itemID, record.receiverBindingID)) == nil
        else { return nil }
        return (store, revision)
    }

    private func directCursorFinalizer(
        outbox: FileOutbox
    ) throws -> OutboxDeliveryCursorFinalizer {
        let cursorStore = try FileSyncCursorStore(
            fileURL: outbox.directoryURL
                .deletingLastPathComponent()
                .appendingPathComponent("sync-cursors.json")
        )
        return OutboxDeliveryCursorFinalizer(
            outbox: outbox,
            cursorStore: cursorStore,
            proofStore: CoreLaneUploadProofStore(),
            pendingGenerationStore: BackgroundSyncSettingsStore()
        )
    }

    @MainActor
    private func scheduleNextDirectUploadIfPossible(generation: UUID) async {
        guard automaticContinuationAdmissionIsOpen, !exclusiveTransfer,
              refillGeneration == generation,
              let outboxDirectory = currentOutboxDirectory() else {
            return
        }
        let settingsStore = receiverSettingsStore
        do {
            guard let scope = try settingsStore.directUploadSnapshot(),
                  let receiverURL = URL(string: scope.direct.receiverURLString) else { return }
            let outbox = try FileOutbox(directory: outboxDirectory)
            outbox.recoverySettingsStore = settingsStore
            _ = try await schedulePendingUploads(
                outbox: outbox,
                receiverURL: receiverURL,
                bearerToken: scope.direct.bearerToken,
                receiverGeneration: scope.generation,
                receiverBindingID: scope.binding,
                refillRequestGeneration: generation,
                isUploadAllowed: { [weak self] in
                    self?.refillGeneration == generation && self?.automaticContinuationAdmissionIsOpen == true
                        && self?.exclusiveTransfer == false && (try? settingsStore.directUploadSnapshot()) == scope
                }
            )
        } catch {
            // The durable FIFO head remains available to the next admitted trigger.
        }
    }

    @MainActor
    func cancelPendingUploads() async -> BackgroundUploadCancellationResult {
        if let cancellationFlight {
            return await cancellationFlight.task.value
        }
        let flightID = UUID()
        let task = Task { @MainActor [weak self] in
            guard let self else {
                return BackgroundUploadCancellationResult(
                    cancelledCount: 0,
                    fullyFinalized: false
                )
            }
            return await self.performPendingUploadCancellation()
        }
        cancellationFlight = (flightID, task)
        resetRefillPresentation()
        let result = await task.value
        if cancellationFlight?.id == flightID {
            cancellationFlight = nil
            resetRefillPresentation()
        }
        return result
    }

    @MainActor
    private func performPendingUploadCancellation() async -> BackgroundUploadCancellationResult {
        await recoverPersistedTaskCompletions()
        guard let ownedTaskIDs = currentOwnedTaskIDs() else {
            return BackgroundUploadCancellationResult(
                cancelledCount: 0,
                fullyFinalized: false
            )
        }
        pendingCancellationFinalizationTaskIDs.formUnion(ownedTaskIDs)
        guard let sessionTasks = await tasks(in: session) else {
            return BackgroundUploadCancellationResult(
                cancelledCount: pendingCancellationFinalizationTaskIDs.count,
                fullyFinalized: false
            )
        }
        let enumeratedTaskIDs = Set(sessionTasks.map(\.taskIdentifier))
        pendingCancellationFinalizationTaskIDs.formUnion(enumeratedTaskIDs)
        pendingCancellationFinalizationTaskIDs.formUnion(
            eventFinalizationCoordinator.stateSnapshot().pendingIDs
        )
        await cancellationBarrier.retainCompletions(
            for: pendingCancellationFinalizationTaskIDs
        )
        sessionTasks.forEach { $0.cancel() }
        guard await drainSessionDelegateQueue() else {
            return BackgroundUploadCancellationResult(
                cancelledCount: pendingCancellationFinalizationTaskIDs.count,
                fullyFinalized: false
            )
        }

        guard let reconciledTasks = await tasks(in: session) else {
            return BackgroundUploadCancellationResult(
                cancelledCount: pendingCancellationFinalizationTaskIDs.count,
                fullyFinalized: false
            )
        }
        let reconciledTaskIDs = Set(reconciledTasks.map(\.taskIdentifier))
        pendingCancellationFinalizationTaskIDs.formUnion(reconciledTaskIDs)
        pendingCancellationFinalizationTaskIDs.formUnion(
            eventFinalizationCoordinator.stateSnapshot().pendingIDs
        )
        await cancellationBarrier.retainCompletions(
            for: pendingCancellationFinalizationTaskIDs
        )
        reconciledTasks.forEach { $0.cancel() }
        guard await drainSessionDelegateQueue() else {
            return BackgroundUploadCancellationResult(
                cancelledCount: pendingCancellationFinalizationTaskIDs.count,
                fullyFinalized: false
            )
        }

        let taskIDsRequiringFinalization = pendingCancellationFinalizationTaskIDs
        let barrierFinalized: Bool
        if taskIDsRequiringFinalization.isEmpty {
            barrierFinalized = true
        } else {
            barrierFinalized = await cancellationBarrier.wait(
                for: taskIDsRequiringFinalization,
                timeout: Self.cancellationCompletionTimeout
            )
        }
        let eventCycleFinalized = await waitForEventFinalizationIdle(
            eventFinalizationCoordinator,
            timeout: Self.cancellationCompletionTimeout
        )
        let preFinalState = eventFinalizationCoordinator.stateSnapshot()
        guard await drainSessionDelegateQueue() else {
            return BackgroundUploadCancellationResult(
                cancelledCount: pendingCancellationFinalizationTaskIDs.count,
                fullyFinalized: false
            )
        }
        guard let finalTasks = await tasks(in: session) else {
            return BackgroundUploadCancellationResult(
                cancelledCount: pendingCancellationFinalizationTaskIDs.count,
                fullyFinalized: false
            )
        }
        finalTasks.forEach { $0.cancel() }
        guard await drainSessionDelegateQueue() else {
            return BackgroundUploadCancellationResult(
                cancelledCount: pendingCancellationFinalizationTaskIDs
                    .union(finalTasks.map(\.taskIdentifier)).count,
                fullyFinalized: false
            )
        }
        let finalTaskIDs = Set(finalTasks.map(\.taskIdentifier))
        let finalState = eventFinalizationCoordinator.stateSnapshot()
        let finalPendingIDs = finalState.pendingIDs
            .union(finalTaskIDs)
            .union(pendingCancellationFinalizationTaskIDs)
        await cancellationBarrier.retainCompletions(for: finalPendingIDs)

        guard let postRetentionTasks = await tasks(in: session) else {
            return BackgroundUploadCancellationResult(
                cancelledCount: pendingCancellationFinalizationTaskIDs.count,
                fullyFinalized: false
            )
        }
        postRetentionTasks.forEach { $0.cancel() }
        guard await drainSessionDelegateQueue() else {
            return BackgroundUploadCancellationResult(
                cancelledCount: pendingCancellationFinalizationTaskIDs
                    .union(postRetentionTasks.map(\.taskIdentifier)).count,
                fullyFinalized: false
            )
        }
        let postRetentionTaskIDs = Set(postRetentionTasks.map(\.taskIdentifier))
        let postRetentionState = eventFinalizationCoordinator.stateSnapshot()
        let finalOwnedTaskIDs = currentOwnedTaskIDs()
        let ownershipLedgerIsEmpty = finalOwnedTaskIDs?.isEmpty == true
        let settledPendingIDs = postRetentionState.pendingIDs
            .union(postRetentionTaskIDs)
            .union(finalPendingIDs)
            .union(finalOwnedTaskIDs ?? taskIDsRequiringFinalization)
        let introducedAfterWait = !settledPendingIDs.isSubset(
            of: taskIDsRequiringFinalization
        )
        let fullyFinalized = BackgroundUploadCancellationCertificationPolicy
            .canCertifyFullyFinalized(
                barrierFinalized: barrierFinalized,
                eventCycleFinalized: eventCycleFinalized,
                finalTaskSetIsEmpty: finalTasks.isEmpty
                    && postRetentionTasks.isEmpty
                    && ownershipLedgerIsEmpty,
                finalCoordinatorIsIdle: postRetentionState.isIdle,
                coordinatorGenerationIsStable:
                    preFinalState.generation == finalState.generation
                    && finalState.generation == postRetentionState.generation,
                introducedTaskAfterWait: introducedAfterWait
            )
        if fullyFinalized {
            pendingCancellationFinalizationTaskIDs.removeAll()
        } else {
            pendingCancellationFinalizationTaskIDs.formUnion(settledPendingIDs)
        }
        return BackgroundUploadCancellationResult(
            cancelledCount: enumeratedTaskIDs
                .union(reconciledTaskIDs)
                .union(finalTaskIDs)
                .union(postRetentionTaskIDs)
                .union(ownedTaskIDs)
                .count,
            fullyFinalized: fullyFinalized
        )
    }

    @MainActor
    func cancelInheritedLegacyUploads() async -> BackgroundUploadCancellationResult {
        if let legacyCancellationFlight {
            return await legacyCancellationFlight.task.value
        }
        let flightID = UUID()
        let task = Task { @MainActor [weak self] in
            guard let self else {
                return BackgroundUploadCancellationResult(
                    cancelledCount: 0,
                    fullyFinalized: false
                )
            }
            return await self.performInheritedLegacyUploadCancellation()
        }
        legacyCancellationFlight = (flightID, task)
        let result = await task.value
        if legacyCancellationFlight?.id == flightID {
            legacyCancellationFlight = nil
        }
        return result
    }

    @MainActor
    private func performInheritedLegacyUploadCancellation() async
        -> BackgroundUploadCancellationResult
    {
        guard let inheritedTasks = await tasks(in: legacyCancellationSession) else {
            return BackgroundUploadCancellationResult(
                cancelledCount: pendingLegacyCancellationFinalizationTaskIDs.count,
                fullyFinalized: false
            )
        }
        let enumeratedTaskIDs = Set(inheritedTasks.map(\.taskIdentifier))
        pendingLegacyCancellationFinalizationTaskIDs.formUnion(enumeratedTaskIDs)
        pendingLegacyCancellationFinalizationTaskIDs.formUnion(
            legacyEventFinalizationCoordinator.stateSnapshot().pendingIDs
        )
        await legacyCancellationBarrier.retainCompletions(
            for: pendingLegacyCancellationFinalizationTaskIDs
        )
        inheritedTasks.forEach { $0.cancel() }
        guard await drainSessionDelegateQueue() else {
            return BackgroundUploadCancellationResult(
                cancelledCount: pendingLegacyCancellationFinalizationTaskIDs.count,
                fullyFinalized: false
            )
        }

        guard let reconciledTasks = await tasks(in: legacyCancellationSession) else {
            return BackgroundUploadCancellationResult(
                cancelledCount: pendingLegacyCancellationFinalizationTaskIDs.count,
                fullyFinalized: false
            )
        }
        let reconciledTaskIDs = Set(reconciledTasks.map(\.taskIdentifier))
        pendingLegacyCancellationFinalizationTaskIDs.formUnion(reconciledTaskIDs)
        pendingLegacyCancellationFinalizationTaskIDs.formUnion(
            legacyEventFinalizationCoordinator.stateSnapshot().pendingIDs
        )
        await legacyCancellationBarrier.retainCompletions(
            for: pendingLegacyCancellationFinalizationTaskIDs
        )
        reconciledTasks.forEach { $0.cancel() }
        guard await drainSessionDelegateQueue() else {
            return BackgroundUploadCancellationResult(
                cancelledCount: pendingLegacyCancellationFinalizationTaskIDs.count,
                fullyFinalized: false
            )
        }

        let taskIDsRequiringFinalization = pendingLegacyCancellationFinalizationTaskIDs
        let barrierFinalized: Bool
        if taskIDsRequiringFinalization.isEmpty {
            barrierFinalized = true
        } else {
            barrierFinalized = await legacyCancellationBarrier.wait(
                for: taskIDsRequiringFinalization,
                timeout: Self.cancellationCompletionTimeout
            )
        }
        let eventCycleFinalized = await waitForEventFinalizationIdle(
            legacyEventFinalizationCoordinator,
            timeout: Self.cancellationCompletionTimeout
        )
        let preFinalState = legacyEventFinalizationCoordinator.stateSnapshot()
        guard await drainSessionDelegateQueue() else {
            return BackgroundUploadCancellationResult(
                cancelledCount: pendingLegacyCancellationFinalizationTaskIDs.count,
                fullyFinalized: false
            )
        }
        guard let finalTasks = await tasks(in: legacyCancellationSession) else {
            return BackgroundUploadCancellationResult(
                cancelledCount: pendingLegacyCancellationFinalizationTaskIDs.count,
                fullyFinalized: false
            )
        }
        finalTasks.forEach { $0.cancel() }
        guard await drainSessionDelegateQueue() else {
            return BackgroundUploadCancellationResult(
                cancelledCount: pendingLegacyCancellationFinalizationTaskIDs
                    .union(finalTasks.map(\.taskIdentifier)).count,
                fullyFinalized: false
            )
        }
        let finalTaskIDs = Set(finalTasks.map(\.taskIdentifier))
        let finalState = legacyEventFinalizationCoordinator.stateSnapshot()
        let finalPendingIDs = finalState.pendingIDs
            .union(finalTaskIDs)
            .union(pendingLegacyCancellationFinalizationTaskIDs)
        await legacyCancellationBarrier.retainCompletions(for: finalPendingIDs)

        guard let postRetentionTasks = await tasks(in: legacyCancellationSession) else {
            return BackgroundUploadCancellationResult(
                cancelledCount: pendingLegacyCancellationFinalizationTaskIDs.count,
                fullyFinalized: false
            )
        }
        postRetentionTasks.forEach { $0.cancel() }
        guard await drainSessionDelegateQueue() else {
            return BackgroundUploadCancellationResult(
                cancelledCount: pendingLegacyCancellationFinalizationTaskIDs
                    .union(postRetentionTasks.map(\.taskIdentifier)).count,
                fullyFinalized: false
            )
        }
        let postRetentionTaskIDs = Set(postRetentionTasks.map(\.taskIdentifier))
        let postRetentionState = legacyEventFinalizationCoordinator.stateSnapshot()
        let settledPendingIDs = postRetentionState.pendingIDs
            .union(postRetentionTaskIDs)
            .union(finalPendingIDs)
        let introducedAfterWait = !settledPendingIDs.isSubset(
            of: taskIDsRequiringFinalization
        )
        let fullyFinalized = BackgroundUploadCancellationCertificationPolicy
            .canCertifyFullyFinalized(
                barrierFinalized: barrierFinalized,
                eventCycleFinalized: eventCycleFinalized,
                finalTaskSetIsEmpty: finalTasks.isEmpty && postRetentionTasks.isEmpty,
                finalCoordinatorIsIdle: postRetentionState.isIdle,
                coordinatorGenerationIsStable:
                    preFinalState.generation == finalState.generation
                    && finalState.generation == postRetentionState.generation,
                introducedTaskAfterWait: introducedAfterWait
            )
        if fullyFinalized {
            pendingLegacyCancellationFinalizationTaskIDs.removeAll()
        } else {
            pendingLegacyCancellationFinalizationTaskIDs.formUnion(settledPendingIDs)
        }
        return BackgroundUploadCancellationResult(
            cancelledCount: enumeratedTaskIDs
                .union(reconciledTaskIDs)
                .union(finalTaskIDs)
                .union(postRetentionTaskIDs)
                .count,
            fullyFinalized: fullyFinalized
        )
    }

    func setBackgroundCompletionHandler(
        forSessionIdentifier identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        if identifier == Self.sessionIdentifier {
            // A rejected disconnect can separate wake registration from a
            // later callback. Recheck the callback's generation after completing iOS work.
            Self.dispatchCompletionHandler(eventFinalizationCoordinator.setCompletionHandler { [weak self] in
                completionHandler()
                Task { @MainActor [weak self] in
                    guard let self, let generation = self.refillAfterEventsGeneration,
                          self.refillGeneration == generation else { return }
                    self.refillAfterEventsGeneration = nil
                    let id = self.deferredRefill?.id
                    self.deferredRefill = nil
                    defer { if let id { self.endRefillPresentation(id) } }
                    await self.scheduleNextDirectUploadIfPossible(generation: generation)
                }
            })
            _ = session
            return
        }
        if Self.legacySessionIdentifiers.contains(identifier) {
            Self.dispatchCompletionHandler(
                legacyEventFinalizationCoordinator.setCompletionHandler(completionHandler)
            )
            _ = legacyCancellationSession
            Task { @MainActor [weak self] in
                _ = await self?.cancelInheritedLegacyUploads()
            }
            return
        }
        completionHandler()
    }

    func currentScheduledItemIDs(afterSnapshot: (@Sendable () async -> Void)? = nil) async -> Set<String>? {
        let latch = BoundedAsyncValueLatch<[URLSessionTask]>()
        session.getAllTasks { tasks in
            latch.resolve(tasks)
        }
        guard let tasks = await latch.wait(timeout: Self.cancellationCompletionTimeout) else {
            return nil
        }
        await afterSnapshot?()
        // This snapshot is advisory. It may predate a completion and must
        // never add an ID to the delegate event cycle.
        let parsedItemIDs = tasks.compactMap { task in
            BackgroundOutboxTaskDescriptor.itemID(fromTaskDescription: task.taskDescription)
        }
        guard parsedItemIDs.count == tasks.count else { return nil }
        return Set(parsedItemIDs)
    }

    private func currentLegacyTaskIDs() async -> Set<Int>? {
        #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        if testConfiguration != nil { return [] }
        #endif
        let latch = BoundedAsyncValueLatch<[URLSessionTask]>()
        legacyCancellationSession.getAllTasks { tasks in
            latch.resolve(tasks)
        }
        guard let tasks = await latch.wait(timeout: Self.cancellationCompletionTimeout) else {
            return nil
        }
        return Set(tasks.map(\.taskIdentifier))
    }

    @MainActor
    func hasPendingUploadTasks() async -> Bool {
        await recoverPersistedTaskCompletions()
        guard let ownedTaskIDs = currentOwnedTaskIDs() else { return true }
        if !ownedTaskIDs.isEmpty { return true }
        for _ in 0 ..< 3 {
            let currentStateBefore = eventFinalizationCoordinator.stateSnapshot()
            let legacyStateBefore = legacyEventFinalizationCoordinator.stateSnapshot()
            guard let currentItemIDs = await currentScheduledItemIDs() else {
                return true
            }
            guard let legacyTaskIDs = await currentLegacyTaskIDs() else {
                return true
            }
            let currentStateAfter = eventFinalizationCoordinator.stateSnapshot()
            let legacyStateAfter = legacyEventFinalizationCoordinator.stateSnapshot()
            if !pendingCancellationFinalizationTaskIDs.isEmpty
                || !pendingLegacyCancellationFinalizationTaskIDs.isEmpty
                || !currentItemIDs.isEmpty
                || !legacyTaskIDs.isEmpty
                || !currentStateAfter.isIdle
                || !legacyStateAfter.isIdle
            {
                return true
            }
            if currentStateBefore.generation == currentStateAfter.generation,
               legacyStateBefore.generation == legacyStateAfter.generation {
                return false
            }
        }
        return true
    }

    private func tasks(in session: URLSession) async -> [URLSessionTask]? {
        let latch = BoundedAsyncValueLatch<[URLSessionTask]>()
        session.getAllTasks { tasks in
            latch.resolve(tasks)
        }
        guard let tasks = await latch.wait(timeout: Self.cancellationCompletionTimeout) else {
            return nil
        }
        #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        if testConfiguration != nil, session === self.session {
            let ids = Set(tasks.map(\.taskIdentifier))
            return tasks + restoredTasks.filter { $0.state == .suspended && !ids.contains($0.taskIdentifier) }
        }
        #endif
        return tasks
    }

    private func waitForEventFinalizationIdle(
        _ coordinator: BackgroundEventFinalizationCoordinator<Int>,
        timeout: TimeInterval
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !coordinator.stateSnapshot().isIdle {
            if Task.isCancelled || Date() >= deadline {
                return false
            }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        return true
    }

    private func drainSessionDelegateQueue() async -> Bool {
        let latch = BoundedAsyncValueLatch<Void>()
        sessionDelegateQueue.addOperation {
            latch.resolve(())
        }
        return await latch.wait(timeout: Self.cancellationCompletionTimeout) != nil
    }

    private func rememberOutboxDirectory(_ directory: URL) {
        stateLock.lock()
        outboxDirectory = directory
        stateLock.unlock()
    }

    private func currentOutboxDirectory() -> URL? {
        stateLock.lock()
        let directory = outboxDirectory
        stateLock.unlock()
        return directory ?? Self.defaultOutboxDirectory()
    }

    private func currentOwnedTaskIDs() -> Set<Int>? {
        guard let taskOwnershipStore,
              let records = try? taskOwnershipStore.records() else {
            return nil
        }
        // A held receipt cannot produce a cancellation callback. Confirmed
        // reset still requires the actual removal of every journal owner.
        let resetting = currentOutboxDirectory().map { FileOutbox.destructiveRecoveryIsRequested(directory: $0) } ?? true
        return Set(records.filter { resetting || $0.completion?.isUnboundAcceptance != true }.map(\.taskID))
    }

    @MainActor
    private func releaseMissingOwners(_ records: [BackgroundUploadTaskOwnership]) async {
        // A rename can succeed while every verification read fails. Recheck
        // the exact missing owner even if it no longer appears on disk.
        let recordedIDs = Set(records.map(\.taskID))
        // A visible record owns its own retry or late callback again.
        unverifiedRemovals = unverifiedRemovals.filter { !recordedIDs.contains($0.key) }
        let candidates = records.filter { $0.completion == nil && !leasedTaskIDs.contains($0.taskID) } + unverifiedRemovals.values
        let before = eventFinalizationCoordinator.stateSnapshot()
        guard !candidates.isEmpty, before.isIdle, let taskOwnershipStore,
              let first = await tasks(in: session), await drainSessionDelegateQueue(),
              let second = await tasks(in: session), await drainSessionDelegateQueue(),
              before.generation == eventFinalizationCoordinator.stateSnapshot().generation,
              Set(first.map(\.taskIdentifier)) == Set(second.map(\.taskIdentifier)) else { return }
        let live = Set(second.map(\.taskIdentifier))
        for owner in candidates where !live.contains(owner.taskID) {
            guard before.generation == eventFinalizationCoordinator.stateSnapshot().generation,
                  !leasedTaskIDs.contains(owner.taskID), !reconciling.contains(owner.taskID),
                  let directory = currentOutboxDirectory() else { continue }
            do {
                if recordedIDs.contains(owner.taskID) {
                    let outbox = try FileOutbox(directory: directory)
                    outbox.recoverySettingsStore = receiverSettingsStore
                    if !outbox.terminalResetRequestIsActive {
                        try outbox.preserveUnconfirmedParent(
                            itemID: owner.itemID, binding: owner.receiverBindingID, generation: owner.receiverGeneration
                        )
                    }
                    guard before.generation == eventFinalizationCoordinator.stateSnapshot().generation else { continue }
                    do {
                        guard try taskOwnershipStore.releaseAbsentOwner(owner) else { continue }
                    } catch {
                        unverifiedRemovals[owner.taskID] = owner
                        guard try taskOwnershipStore.record(forTaskID: owner.taskID) == nil else { continue }
                    }
                } else {
                    guard unverifiedRemovals[owner.taskID] == owner,
                          try taskOwnershipStore.record(forTaskID: owner.taskID) == nil else { continue }
                }
            } catch { continue }
            unverifiedRemovals[owner.taskID] = nil
            pendingCancellationFinalizationTaskIDs.remove(owner.taskID)
            await cancellationBarrier.complete(owner.taskID)
        }
    }

    @MainActor
    func recoverPersistedTaskCompletions() async {
        await recoverPersistedTaskCompletions(notify: true)
    }

    @MainActor
    private func recoverPersistedTaskCompletions(notify: Bool) async {
        let generation = refillGeneration
        defer { if notify { flightChanged?(generation) } }
        guard let taskOwnershipStore, (try? taskOwnershipStore.retryCompletions()) != nil,
              let records = try? taskOwnershipStore.records() else { return }
        await releaseMissingOwners(records)
        for record in records {
            guard collecting.active[record.taskID] == nil, let completion = record.completion,
                  (try? taskOwnershipStore.record(forTaskID: record.taskID)) == record,
                  reconciling.insert(record.taskID).inserted else { continue }
            defer { reconciling.remove(record.taskID); notifySettlement() }
            let descriptor = DirectUploadCompletionDescriptor(
                itemID: record.itemID,
                receiverGeneration: record.receiverGeneration,
                receiverBindingID: record.receiverBindingID
            )
            guard let finalizationOutcome = await finishCompletedUpload(
                taskID: record.taskID, descriptor: descriptor,
                completion: completion
            ) else {
                continue
            }
            await cancellationBarrier.complete(record.taskID)
            let confirmed = removalConfirmation(
                taskID: record.taskID, descriptor: descriptor, generation: finalizationOutcome == .retired ? generation : nil
            )
            do {
                try taskOwnershipStore.removeFinalized(record) { confirmed() }
                flightChanged?(generation)
            } catch {
                _ = try? taskOwnershipStore.records()
            }
        }
    }

    // The store confirms removal exactly once, possibly on a later locked
    // read. Complete the wake independently of any subsequent network work.
    private func removalConfirmation(
        taskID: Int, descriptor: DirectUploadCompletionDescriptor, generation: UUID?
    ) -> @Sendable () -> Void {
        // A delayed confirmation must retain the original no-refill decision
        // even if disconnect has already rejected a nonempty queue.
        let allowRefill = stateLock.withLock {
            disconnectSettlements == 0 && disconnectGeneration == generation && pendingRefills != nil
        }
        return { [weak self, eventFinalizationCoordinator] in
            Self.dispatchCompletionHandler(eventFinalizationCoordinator.complete(taskID))
            // Bridge the gap before the refill task starts, including a
            // removal confirmed by a later read on the delegate queue.
            if allowRefill, let generation, let id = self?.beginRefillPresentation(descriptor, generation: generation) {
                Task { @MainActor [weak self] in
                    guard let self, self.stateLock.withLock({ self.pendingRefills?[id] != nil }) else { return }
                    defer { self.endRefillPresentation(id) }
                    await self.scheduleNextDirectUploadIfPossible(generation: generation)
                }
            }
        }
    }

    private static func dispatchCompletionHandler(_ completionHandler: (() -> Void)?) {
        guard let completionHandler else { return }
        let box = BackgroundCompletionHandlerBox(completionHandler)
        DispatchQueue.main.async {
            box.call()
        }
    }

    private static func defaultOutboxDirectory() -> URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("HealthBridgeCompanion", isDirectory: true)
            .appendingPathComponent("Outbox", isDirectory: true)
    }

    private static func defaultTaskOwnershipFileURL() -> URL? {
        defaultOutboxDirectory()?
            .deletingLastPathComponent()
            .appendingPathComponent("background-upload-task-ownership-v1.json")
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive data: Data
    ) {
        guard !Self.legacySessionIdentifiers.contains(session.configuration.identifier ?? ""),
              let response = dataTask.response as? HTTPURLResponse,
              response.url == dataTask.originalRequest?.url,
              response.statusCode == 202 || response.statusCode == 409 else { return }
        appendResponseData(data, for: dataTask.taskIdentifier)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        // The background daemon follows redirects without consulting the delegate.
        // Require evidence of a direct POST even when timing diagnostics are off.
        guard !Self.legacySessionIdentifiers.contains(session.configuration.identifier ?? "") else { return }
        stateLock.lock()
        redirectCounts[task.taskIdentifier] = metrics.redirectCount
        stateLock.unlock()
        guard session.configuration.identifier == Self.sessionIdentifier,
              UserDefaults.standard.bool(forKey: AutomaticSyncDiagnosticStore.timingPreference) else { return }
        let timing = AutomaticSyncNetworkTiming(
            resume: metrics.taskInterval.start,
            network: metrics.transactionMetrics.first?.fetchStartDate,
            responseEnd: metrics.transactionMetrics.last?.responseEndDate
        )
        stateLock.lock()
        defer { stateLock.unlock() }
        if networkTimings.count >= 32 { networkTimings.removeAll() }
        networkTimings[task.taskIdentifier] = timing
    }

    private func finishUnownedCallback(_ taskID: Int) {
        Task { @MainActor in
            await cancellationBarrier.complete(taskID)
            Self.dispatchCompletionHandler(eventFinalizationCoordinator.complete(taskID))
            _ = stateLock.withLock { completingTaskIDs.remove(taskID) }
            notifySettlement()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let generation = refillGeneration
        let callback = ContinuousClock.now
        let callbackDate = Date()
        let taskID = task.taskIdentifier
        if let identifier = session.configuration.identifier,
           Self.legacySessionIdentifiers.contains(identifier) {
            legacyEventFinalizationCoordinator.begin(taskID)
            let completionBarrier = legacyCancellationBarrier
            let finalizationCoordinator = legacyEventFinalizationCoordinator
            Task {
                await completionBarrier.complete(taskID)
                Self.dispatchCompletionHandler(finalizationCoordinator.complete(taskID))
            }
            return
        }

        let responseBody = takeResponseBody(for: taskID)
        stateLock.lock()
        let redirectCount = redirectCounts.removeValue(forKey: taskID)
        let timing = networkTimings.removeValue(forKey: taskID)
        let discarded = discardedTaskIDs.remove(taskID) != nil
        completingTaskIDs.insert(taskID)
        stateLock.unlock()
        eventFinalizationCoordinator.begin(taskID)
        let completionBarrier = cancellationBarrier
        if discarded {
            finishUnownedCallback(taskID)
            return
        }
        let ownershipRecord: BackgroundUploadTaskOwnership?
        let needsJournal: Bool
        do {
            ownershipRecord = try taskOwnershipStore?.record(forTaskID: taskID)
            needsJournal = ownershipRecord != nil
        } catch {
            // An unreadable ledger may still own this task.
            ownershipRecord = nil
            needsJournal = true
        }
        if ownershipRecord?.completion?.isUnboundAcceptance == true {
            finishUnownedCallback(taskID)
            return
        }
        // Always settle the journal's owner. The independently captured task
        // description must also match it before the response can grant credit.
        let parsed = BackgroundOutboxTaskDescriptor.descriptor(fromTaskDescription: task.taskDescription)
        let descriptor = ownershipRecord.map {
            DirectUploadCompletionDescriptor(itemID: $0.itemID, receiverGeneration: $0.receiverGeneration,
                                             receiverBindingID: $0.receiverBindingID)
        } ?? parsed.map {
            DirectUploadCompletionDescriptor(itemID: $0.itemID, receiverGeneration: $0.receiverGeneration,
                                             receiverBindingID: $0.receiverBindingID)
        }
        guard let descriptor else {
            finishUnownedCallback(taskID)
            return
        }
        let expectation = parsed.flatMap { task -> ReceiverBatchExpectation? in
            guard task.itemID == descriptor.itemID,
                  task.receiverGeneration == descriptor.receiverGeneration,
                  task.receiverBindingID == descriptor.receiverBindingID else { return nil }
            return ownershipRecord?.expectation
        }
        let completion = BackgroundUploadTaskCompletion(
            originalRequest: task.originalRequest, currentRequest: task.currentRequest,
            redirectCount: redirectCount, response: task.response as? HTTPURLResponse,
            responseBody: responseBody, expectation: expectation, error: error,
            taskDescription: task.taskDescription
        )
        let statusCode = completion.statusCode
        let completionMetadataPersisted: Bool
        if !needsJournal {
            completionMetadataPersisted = true
        } else if let taskOwnershipStore {
            do {
                try taskOwnershipStore.recordCompletion(completion, forTaskID: taskID)
                completionMetadataPersisted = true
            } catch {
                completionMetadataPersisted = false
            }
        } else {
            completionMetadataPersisted = false
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.leasedTaskIDs.remove(taskID)
            self.flightChanged?(generation)
            defer {
                _ = self.stateLock.withLock { self.completingTaskIDs.remove(taskID) }
                self.notifySettlement()
                self.flightChanged?(generation)
            }
            guard self.reconciling.insert(taskID).inserted else { return }
            defer { self.reconciling.remove(taskID) }
            AutomaticSyncDiagnosticStore().updateStage(descriptor.itemID) {
                $0.callback(status: statusCode, metrics: timing, now: callbackDate)
            }
            let persisted = completionMetadataPersisted || (try? self.taskOwnershipStore?.retryCompletions()) != nil
            let finalizationOutcome = await self.collecting.finalize(
                taskID: taskID, completionMetadataPersisted: persisted
            ) {
                await self.finishCompletedUpload(taskID: taskID, descriptor: descriptor, completion: completion, callback: callback)
            }
            guard let finalizationOutcome else { return }
            await completionBarrier.complete(taskID)
            let retrySibling = finalizationOutcome == .retained && completion.sleepMinimumResetEpoch == nil
                && (error as? URLError)?.code != .cancelled && ![401, 403].contains(statusCode ?? 0)
            let confirmed = self.removalConfirmation(
                taskID: taskID, descriptor: descriptor, generation: finalizationOutcome == .retired || retrySibling ? generation : nil
            )
            if needsJournal {
                guard let taskOwnershipStore = self.taskOwnershipStore else { return }
                let owner = BackgroundUploadTaskOwnership(
                    taskID: taskID, itemID: descriptor.itemID, receiverGeneration: descriptor.receiverGeneration,
                    receiverBindingID: descriptor.receiverBindingID, completion: completion
                )
                do {
                    try taskOwnershipStore.removeFinalized(owner) { confirmed() }
                } catch {
                    _ = try? taskOwnershipStore.records()
                }
            } else {
                confirmed()
            }
        }
    }

    @MainActor
    private func finishCompletedUpload(
        taskID: Int, descriptor: DirectUploadCompletionDescriptor,
        completion: BackgroundUploadTaskCompletion,
        callback: ContinuousClock.Instant? = nil
    ) async -> DirectUploadFinalizationOutcome? {
        // URLSession callbacks can interleave at Sleep storage awaits. Serialize
        // only the local proof transaction, never the network requests.
        do { try await callbackGate.acquire() } catch { return nil }
        let outcome = await commitCompletion(taskID, descriptor, completion, callback)
        await callbackGate.release()
        return outcome
    }

    // Reset publishes its durable marker before draining URLSession. It owns
    // deletion across relaunch, so release only the exact journaled owner,
    // without granting cursor progress, recording acceptance or refilling.
    @MainActor
    private func transferToConfirmedReset(
        _ taskID: Int, _ descriptor: DirectUploadCompletionDescriptor,
        _ completion: BackgroundUploadTaskCompletion, outbox: FileOutbox
    ) throws -> DirectUploadFinalizationOutcome? {
        let expected = BackgroundUploadTaskOwnership(
            taskID: taskID, itemID: descriptor.itemID, receiverGeneration: descriptor.receiverGeneration,
            receiverBindingID: descriptor.receiverBindingID, completion: completion
        )
        guard outbox.terminalResetRequestIsActive,
              try taskOwnershipStore?.record(forTaskID: taskID) == expected else { return nil }
        return .stale
    }

    @MainActor
    private func commitCompletion(
        _ taskID: Int, _ descriptor: DirectUploadCompletionDescriptor, _ completion: BackgroundUploadTaskCompletion,
        _ callback: ContinuousClock.Instant?
    ) async -> DirectUploadFinalizationOutcome? {
        guard let outboxDirectory = currentOutboxDirectory() else { return nil }
        guard let outbox = try? FileOutbox(directory: outboxDirectory) else { return nil }
        do {
            let settingsStore = receiverSettingsStore
            outbox.recoverySettingsStore = settingsStore
            if outbox.terminalResetRequestIsActive {
                return try transferToConfirmedReset(taskID, descriptor, completion, outbox: outbox)
            }
            // Only a successfully read connection can prove an owner stale.
            // A locked credential store leaves the journal intact for replay.
            let authority = try settingsStore.directUploadSnapshot()
            if completion.isUnboundAcceptance {
                guard let item = try outbox.pendingItem(id: descriptor.itemID) else {
                    // A pending Sleep journal can recreate the same bytes
                    // under a fresh item ID even after the file disappeared.
                    if try await payloadlessSleepOwner(descriptor, outbox: outbox) != nil { return nil }
                    return .stale
                }
                // An old Sleep generation is already quarantined by its sealed
                // ledger. Other files can be retried after a generation change,
                // so retain their receipts until verified recovery or reset.
                if let authority, descriptor.receiverGeneration != authority.generation,
                   try outbox.directHold([item], generation: authority.generation) == .sleepGeneration {
                    return .stale
                }
                return nil
            }
            guard let authority, completion.matches(descriptor, authority: authority) else { return .stale }
            let validate = { @MainActor in
                try Task.checkCancellation()
                try outbox.requireUploadAdmission()
                guard try settingsStore.directUploadSnapshot() == authority else { throw CancellationError() }
            }
            if completion.isAcceptedResponse {
                let scope = (descriptor.itemID, descriptor.receiverBindingID)
                if try outbox.acceptedFinalizationHold(matching: scope)?.reason == .proofMissing {
                    let finalized = try await directCursorFinalizer(outbox: outbox).recoverDirectSleepAcknowledgment(
                        itemID: descriptor.itemID, receiverBindingID: descriptor.receiverBindingID,
                        receiverGeneration: descriptor.receiverGeneration,
                        sleepStore: FileSleepSyncManifestStore(fileURL: outboxDirectory.deletingLastPathComponent()
                            .appendingPathComponent("sleep-sync-manifest-v1.json")), validate: validate
                    )
                    try validate()
                    guard try finalized || outbox.acceptedFinalizationHold(matching: scope)?.reason == .proofMissing else {
                        return nil
                    }
                    // The outbox owns any remaining ACK and observer debt.
                    if finalized { notifyAcceptedWork(descriptor, authority: authority) }
                    return .retired
                }
            }
            let outcome = try await DirectUploadFinalizer.finishForSync(
                descriptor: descriptor,
                completion: completion,
                currentReceiverGeneration: authority.generation,
                currentReceiverBindingID: authority.binding,
                validate: validate,
                recoverSleepBaseline: { itemID, minimumResetEpoch in
                    let manifestStore = try FileSleepSyncManifestStore(
                        fileURL: outboxDirectory
                            .deletingLastPathComponent()
                            .appendingPathComponent("sleep-sync-manifest-v1.json")
                    )
                    try await SleepBaselineRejectionRecovery.recover(
                        itemID: itemID,
                        minimumResetEpoch: minimumResetEpoch,
                        outbox: outbox,
                        manifestStore: manifestStore,
                        epochStore: SleepResetEpochStore(),
                        validate: validate
                    )
                },
                retire: { itemID, receiverBindingID in
                    try await self.directCursorFinalizer(outbox: outbox)
                        .recordDirectReceiverAcceptanceForSync(
                            descriptor: descriptor,
                            sleepStore: try FileSleepSyncManifestStore(
                                fileURL: outboxDirectory.deletingLastPathComponent()
                                    .appendingPathComponent("sleep-sync-manifest-v1.json")
                            ),
                            validate: validate,
                            onNewAcceptance: {
                                guard (try? settingsStore.directUploadSnapshot()) == authority else { return }
                                outbox.automaticSyncDiagnosticStore.updateStage(itemID) {
                                    $0.stage = .accepted
                                    $0.callbackToAcceptanceMS = AutomaticSyncStageTiming.elapsed(since: callback)
                                }
                                self.acceptedTransferStore.record(LastAcceptedTransferObservation(
                                    bindingID: descriptor.receiverBindingID,
                                    generation: descriptor.receiverGeneration,
                                    observedAt: Date(),
                                    evidenceKind: .directResponse
                                ))
                            }
                        )
                    // A replayed successful callback may follow durable payload retirement.
                    outbox.noteDiagnosticFinalization(itemID, callback: callback)
                    outbox.noteDiagnosticDelivery(itemID: itemID, outcome: .accepted)
                }
            )
            if outcome == .retired, completion.isAcceptedResponse {
                notifyAcceptedWork(descriptor, authority: authority)
            }
            if outcome == .retained {
                if !outbox.terminalResetRequestIsActive, !completion.isAcceptedResponse, completion.sleepMinimumResetEpoch == nil,
                   try settingsStore.directUploadSnapshot() == authority {
                    if cancellationFlight != nil && completion.hadTransportError {
                        try outbox.preserveUnconfirmedParent(
                            itemID: descriptor.itemID, binding: descriptor.receiverBindingID, generation: descriptor.receiverGeneration
                        )
                    } else {
                        try outbox.recordDirectFailure(
                            itemID: descriptor.itemID, generation: descriptor.receiverGeneration,
                            status: completion.hadTransportError ? nil : completion.statusCode
                        )
                    }
                }
                outbox.noteDiagnosticDelivery(itemID: descriptor.itemID, outcome: .failed)
            }
            return outcome
        } catch {
            // A confirmed reset can also begin during a Sleep storage await.
            // Every other failure leaves the receipt durable for later replay.
            return try? transferToConfirmedReset(taskID, descriptor, completion, outbox: outbox)
        }
    }

    private func appendResponseData(_ data: Data, for taskID: Int) {
        stateLock.lock()
        var body = responseBodiesByTaskID[taskID] ?? Data()
        // Keep one overflow byte so a valid prefix cannot authenticate a truncated response.
        let remainingCapacity = max(0, ReceiverClient.maximumBatchResponseBytes + 1 - body.count)
        if remainingCapacity > 0 {
            body.append(data.prefix(remainingCapacity))
            responseBodiesByTaskID[taskID] = body
        }
        stateLock.unlock()
    }

    private func takeResponseBody(for taskID: Int) -> Data? {
        stateLock.lock()
        let body = responseBodiesByTaskID.removeValue(forKey: taskID)
        stateLock.unlock()
        return body
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        if let identifier = session.configuration.identifier,
           Self.legacySessionIdentifiers.contains(identifier) {
            Self.dispatchCompletionHandler(
                legacyEventFinalizationCoordinator.markEventsFinished()
            )
            return
        }
        Self.dispatchCompletionHandler(
            eventFinalizationCoordinator.markEventsFinished()
        )
    }
}

@MainActor
final class HealthBridgeBackgroundURLSessionAppDelegate: NSObject, UIApplicationDelegate {
    let applicationRuntime: HealthBridgeCompanionApplicationRuntime

    override convenience init() {
        self.init(applicationRuntime: .shared)
    }

    init(applicationRuntime: HealthBridgeCompanionApplicationRuntime) {
        self.applicationRuntime = applicationRuntime
        super.init()
    }

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        BackgroundRefreshScheduler.registerDirectProcessing(runtime: applicationRuntime.automaticSyncRuntime)
        applicationRuntime.prepareForBackgroundLaunch()
        Task { @MainActor [applicationRuntime = self.applicationRuntime] in
            await applicationRuntime.bootstrap()
        }
        return true
    }

    func applicationProtectedDataWillBecomeUnavailable(_ application: UIApplication) {
        applicationRuntime.automaticSyncRuntime.protectedDataWillBecomeUnavailable()
    }

    func applicationProtectedDataDidBecomeAvailable(_ application: UIApplication) {
        applicationRuntime.automaticSyncRuntime.protectedDataDidBecomeAvailable()
    }

    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        BackgroundURLSessionOutboxUploader.shared.setBackgroundCompletionHandler(
            forSessionIdentifier: identifier,
            completionHandler: completionHandler
        )
    }
}
#endif
