import Foundation
#if canImport(HealthKit)
import HealthKit
#endif
#if os(iOS)
import UIKit
#endif

// The main actor may be blocked in protected storage. A single timer can
// acknowledge the burst independently. UIKit ownership stays on MainActor.
private final class ObserverWatchdog: @unchecked Sendable {
    private let lock = NSLock()
    private typealias Ticket = BackgroundSyncSettingsStore.ObserverRecovery.Ticket
    private struct Pending {
        let completion: BackgroundObserverAcknowledgement
        var recovery: Ticket?
    }

    private let marker: BackgroundSyncSettingsStore.ObserverRecovery
    private var pending: [UUID: Pending] = [:]
    private var deliveries: [UUID: BackgroundObserverAcknowledgement] = [:]
    private var timer: Task<Void, Never>?
    private var deadline: TimeInterval = .infinity
    private var expiry: (@MainActor @Sendable () -> Void)?

    init(marker: BackgroundSyncSettingsStore.ObserverRecovery) {
        self.marker = marker
    }

    // The HealthKit lifecycle also calls completion when admission returns.
    // Give it the same revocable, once-only completion as the watchdog.
    func delivery(_ id: UUID, _ completion: BackgroundObserverAcknowledgement) -> BackgroundObserverAcknowledgement {
        lock.withLock { deliveries[id] = completion }
        return BackgroundObserverAcknowledgement { [self] in
            remove(id)
            let original = lock.withLock { deliveries.removeValue(forKey: id) }
            original?.call()
        }
    }

    func withhold(_ id: UUID) {
        lock.withLock { deliveries[id] = nil }
        remove(id)
    }

    func add(_ id: UUID, _ completion: BackgroundObserverAcknowledgement,
             recovery: BackgroundSyncSettingsStore.ObserverRecovery.Ticket) {
        lock.withLock { pending[id] = Pending(completion: completion, recovery: recovery) }
    }

    func admitted(_ id: UUID) {
        lock.withLock { pending[id]?.recovery = nil }
    }

    func remove(_ id: UUID) {
        lock.withLock {
            pending[id] = nil
            if pending.isEmpty {
                timer?.cancel()
                timer = nil
                deadline = .infinity
                expiry = nil
            }
        }
    }

    func arm(until end: TimeInterval, expire: (@MainActor @Sendable () -> Void)? = nil) {
        lock.withLock {
            if let expire { expiry = expire }
            guard end < deadline else { return }
            deadline = end
            timer?.cancel()
            timer = Task.detached { [weak self] in
                let delay = max(0, end - ProcessInfo.processInfo.systemUptime)
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                self?.fire()
            }
        }
    }

    private func fire() {
        lock.lock()
        guard !Task.isCancelled else { lock.unlock(); return }
        let callbacks = pending.values
        let expire = expiry
        pending.removeAll()
        deadline = .infinity
        expiry = nil
        lock.unlock()
        // The earliest deadline can overtake a later callback before its
        // MainActor hop. Persist one fallback per scope before acknowledging
        // those callbacks. If both writes fail, admission still owns completion.
        for callback in callbacks where callback.recovery == nil { callback.completion.call() }
        for ticket in Set(callbacks.compactMap(\.recovery)) {
            guard marker.recordWithRetry(ticket) else { continue }
            for callback in callbacks where callback.recovery == ticket { callback.completion.call() }
        }
        Task { @MainActor in expire?() }
    }
}

@MainActor
final class AutomaticSyncRuntime {
    unowned let viewModel: HealthBridgeCompanionViewModel

    @MainActor
    struct Platform {
        var scheduleRefresh: (HealthBridgeCompanionViewModel) -> Void = {
            BackgroundRefreshScheduler.scheduleNextRefreshIfNeeded(viewModel: $0)
        }
        var cancelRefresh: () -> Void = { BackgroundRefreshScheduler.cancelPendingRefresh() }
        var consumeRefresh: () -> Void = { BackgroundRefreshScheduler.noteRequestConsumed() }
        var setUploadAdmission: (Bool) -> Void = {
            #if os(iOS)
            BackgroundURLSessionOutboxUploader.shared.setAutomaticContinuationAdmissionOpen($0)
            #endif
        }
        var beginBackgroundOwner: @MainActor (@escaping AutomaticSyncEngine.CancelOwner) -> AutomaticSyncEngine.FinishOwner? = { cancelOwner in
            #if os(iOS)
            let identifier = UIApplication.shared.beginBackgroundTask(
                withName: "HealthBridge automatic sync",
                expirationHandler: cancelOwner
            )
            guard identifier != .invalid else { return nil }
            return {
                UIApplication.shared.endBackgroundTask(identifier)
            }
            #else
            return {}
            #endif
        }
        var observerLimit: TimeInterval = 5
        var safetyMargin: TimeInterval = 0.5
        var monotonic: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
        var scheduleDeadline: ((TimeInterval, @escaping @MainActor () -> Void) -> Task<Void, Never>)?
        #if canImport(HealthKit)
        var healthDataAvailable: () -> Bool = { HKHealthStore.isHealthDataAvailable() }
        var backgroundDeliveryCoordinator = HealthKitBackgroundDeliveryCoordinator()
        #endif
    }

    private let platform: Platform

    private struct Observer {
        let lane: String
        let generation: Int?
        let completion: BackgroundObserverAcknowledgement
        let resumed: CheckedContinuation<Date, Never>
    }

    private var observers: [UUID: Observer] = [:]
    private var assertionID: UUID?
    private var deadlineID: UUID?
    private var takingOver = false
    private var finishAssertion: AutomaticSyncEngine.FinishOwner?
    private var watchdog: Task<Void, Never>?
    private let acknowledgements: ObserverWatchdog
    private var deadline: TimeInterval?
    private var stopped = false
    private var observerEpoch: UInt64 = 0
    private var isActivated = false
    private var hasActivatedReadyWork = false
    private var foregroundOpportunityConsumed = false
    private var sceneEpoch: UInt64 = 0
    private var launchEpoch: UInt64 = 0
    private var foregroundCatchUpTask: Task<Void, Never>? {
        // Capture on this actor before the newly scheduled task can submit.
        didSet {
            launchEpoch = sceneEpoch
            if foregroundCatchUpTask == nil { unlockRetryQueued = false }
        }
    }
    var launchIsCurrent: Bool { foregroundCatchUpTask == nil || launchEpoch == sceneEpoch }
    private var unlockRetryQueued = false
    #if canImport(HealthKit)
    private var backgroundDeliveryCoordinator: HealthKitBackgroundDeliveryCoordinator {
        platform.backgroundDeliveryCoordinator
    }
    #endif

    private final class ProcessingRequest {
        let generation: String?
        var succeeded: Bool?

        init(generation: String?) { self.generation = generation }
    }

    private var pendingProcessing: [UUID: ProcessingRequest] = [:]
    private var preparingProcessingGrants = 0
    var isPreparingProcessingGrant: Bool { preparingProcessingGrants > 0 }

    private lazy var engine = AutomaticSyncEngine(
        pendingStore: viewModel.automaticSyncSettingsStore,
        processType: { @MainActor [weak viewModel] typeCode, pendingGenerations in
            guard let viewModel else { return .blocked }
            return await viewModel.processAutomaticSyncType(
                typeCode,
                pendingGenerations: pendingGenerations
            )
        },
        processRepair: { @MainActor [weak viewModel] type, pending in
            guard let viewModel else { return .blocked }
            return await viewModel.processAutomaticSyncType(type, pendingGenerations: pending, daily: true)
        },
        performOpportunity: { @MainActor [weak self, weak viewModel] opportunity, processPendingTypes in
            guard let self, let viewModel else { return }
            defer { self.deferObservers(opportunity.observerIDs) }
            guard viewModel.protectedDataAvailable() else { return }
            // Requests arriving during this await belong to the next coalesced
            // opportunity, even when it takes another trigger's diagnostic ID.
            let processing = opportunity.processingRequestIDs.compactMap {
                self.pendingProcessing.removeValue(forKey: $0)
            }
            let succeeded: Bool
            if opportunity.reason == .manualSync {
                succeeded = await viewModel.performManualSyncOpportunity(processPendingTypes: processPendingTypes)
            } else {
                let diagnostic = await viewModel.performAutomaticSyncOpportunity(
                    opportunity: opportunity,
                    processPendingTypes: { [weak self] in
                        // Lanes outside this local snapshot are durably deferred.
                        // Never hold them through delivery or final diagnostics.
                        defer { self?.deferObservers(opportunity.observerIDs) }
                        return try await processPendingTypes()
                    }
                )
                let outcome = diagnostic.record.runOutcome
                succeeded = outcome == .completed || outcome == .deferred
            }
            // Settle each grant before the owner can start unrelated trailing work.
            if !processing.isEmpty, viewModel.protectedDataAvailable() {
                let final = viewModel.directProcessingSnapshot()
                for request in processing {
                    request.succeeded = succeeded && final.generation == request.generation
                        && (final.work == .pending || final.work == .empty)
                }
            }
        },
        startOwner: { @MainActor [weak self] cancelOwner in
            self?.beginOwner(cancelOwner: cancelOwner) ?? {}
        },
        selectReads: { @MainActor [weak viewModel] continuation, pending in
            try await viewModel?.automaticReadJobs(continuation, pending: pending) ?? []
        },
        localBoundary: { [weak self] generations, _ in
            self?.resolveObservers(generations)
        },
        ownsExecution: { [weak self] in
            guard let self else { return false }
            return self.finishAssertion != nil || self.hasIndependentOwner
        },
        launchIsCurrent: { [weak self] in self?.launchIsCurrent == true },
        canStartAutomaticRead: { [weak self] in
            guard let self, self.viewModel.canStartDirectRead else { return false }
            guard self.observerOwnsEngine else { return true }
            return self.deadline.map { self.platform.monotonic() < $0 } ?? true
        }
    )

    init(viewModel: HealthBridgeCompanionViewModel, platform: Platform? = nil) {
        self.viewModel = viewModel
        self.platform = platform ?? Platform()
        acknowledgements = ObserverWatchdog(marker: viewModel.automaticSyncSettingsStore.observerRecovery)
    }

    func prepareForBackgroundLaunch() {
        guard viewModel.automaticSyncLaunchPreparationIsAllowed else { return }
        stopped = false
        platform.setUploadAdmission(viewModel.automaticSyncRuntimeIsReady)
        isActivated = true
        startObservers()
        platform.scheduleRefresh(viewModel)
    }

    func activateIfReady(scheduleOutbox: Bool = true) {
        guard viewModel.automaticSyncRuntimeIsReady else { return }
        stopped = false
        platform.setUploadAdmission(true)
        guard !hasActivatedReadyWork else { return }
        hasActivatedReadyWork = true
        if !isActivated {
            isActivated = true
            startObservers()
        }
        if !isPreparingProcessingGrant {
            platform.scheduleRefresh(viewModel)
            runForegroundCatchUpIfNeeded()
        }
        // Give an admitted Direct catch-up first use of the execution window.
        if scheduleOutbox, viewModel.usesMailboxTransport || foregroundCatchUpTask == nil {
            viewModel.schedulePendingBackgroundOutboxUploadsIfAllowed()
        }
    }

    func suspendUploadAdmission() {
        platform.setUploadAdmission(false)
    }

    func stopAdmission() {
        stopped = true
        viewModel.automaticSyncSettingsStore.observerRecovery.revokeTickets()
        observerEpoch &+= 1
        platform.setUploadAdmission(false)
        isActivated = false
        hasActivatedReadyWork = false
        foregroundOpportunityConsumed = false
        foregroundCatchUpTask?.cancel()
        foregroundCatchUpTask = nil
        engine.cancelActiveOwner()
        finishObservers(Set(observers.keys))
        endAssertion()
        deferredFallback?.cancel()
        deferredFallback = nil
        platform.cancelRefresh()
        #if canImport(HealthKit)
        backgroundDeliveryCoordinator.stop(
            healthTypes: HealthBridgeBackgroundSync.allKnownBackgroundDeliveryHealthTypes
        )
        #endif
        viewModel.setAutomaticSyncActiveObserverCount(0)
    }

    func cancelAndWait() async {
        await engine.cancelAndWait()
    }

    func waitForForegroundCatchUp() async {
        await foregroundCatchUpTask?.value
    }

    func foregroundCatchUpCompletion() -> (@MainActor () async -> Void)? {
        guard let task = foregroundCatchUpTask else { return nil }
        return { await task.value }
    }

    func protectedDataWillBecomeUnavailable() {
        foregroundOpportunityConsumed = false
    }

    func protectedDataDidBecomeAvailable() {
        guard viewModel.protectedDataAvailable(), !stopped, viewModel.canRevalidateBackgroundWork else { return }
        viewModel.noteProtectedDataUnlock()
        let scope = viewModel.automaticSyncConnectionGeneration
        // A locked grant consumed the system request without inspecting
        // storage. Restore the fallback even if the local retry is interrupted.
        scheduleRetry(scope: scope)
        guard viewModel.automaticSyncRuntimeIsReady else {
            // Protected storage may have prevented launch bootstrap. Rejoin its
            // single flight and let normal activation check all prerequisites.
            retryBootstrapAfterUnlock()
            return
        }
        do {
            let pending = try viewModel.automaticSyncSettingsStore.loadPendingObserverTypeCodeGenerations()
            if pending.isEmpty, !viewModel.needsObserverRecovery(scope: scope) {
                let snapshot = viewModel.directProcessingSnapshot()
                guard snapshot.work == .pending || snapshot.work == .unavailable else { return }
            }
        } catch {
            retryBootstrapAfterUnlock()
            return
        }
        if foregroundCatchUpTask != nil {
            if !unlockRetryQueued && engine.isRunning {
                unlockRetryQueued = true
                requestUnlockRetry()
            }
            return
        }
        foregroundOpportunityConsumed = false
        runForegroundCatchUpIfNeeded()
    }

    private func retryBootstrapAfterUnlock() {
        let scope = viewModel.automaticSyncConnectionGeneration
        let alreadyActive = hasActivatedReadyWork
        Task { @MainActor [weak self] in
            guard let self, !self.stopped, self.viewModel.canRevalidateBackgroundWork else { return }
            await self.viewModel.bootstrap()
            guard !self.stopped, scope == self.viewModel.automaticSyncConnectionGeneration else { return }
            self.scheduleRetry(scope: scope)
            if alreadyActive && self.viewModel.automaticSyncRuntimeIsReady {
                self.foregroundOpportunityConsumed = false
                self.runForegroundCatchUpIfNeeded()
            }
        }
    }

    func continueAfterUploads() {
        guard viewModel.protectedDataAvailable(), !stopped, !takingOver, viewModel.directApplicationState().active,
              viewModel.automaticSyncRuntimeIsReady, viewModel.canRevalidateBackgroundWork else { return }
        let snapshot = viewModel.directProcessingSnapshot()
        guard snapshot.work == .pending, !snapshot.ready.isEmpty else { return }
        if engine.isRunning || foregroundCatchUpTask != nil {
            engine.requestRunWithoutWaiting(reason: .launchCatchUp, diagnosticRunID: UUID())
        } else {
            foregroundOpportunityConsumed = false
            runForegroundCatchUpIfNeeded()
        }
    }

    private func requestUnlockRetry() {
        engine.requestRunWithoutWaiting(reason: .launchCatchUp, diagnosticRunID: UUID())
    }

    func runForegroundCatchUpIfNeeded() {
        let opportunityWasConsumed = foregroundOpportunityConsumed
        guard !opportunityWasConsumed else { return }
        reconcileRegistrations()
        guard viewModel.automaticSyncShouldRunForegroundCatchUp(
            opportunityWasConsumed: opportunityWasConsumed
        ),
              foregroundCatchUpTask == nil else {
            return
        }
        foregroundOpportunityConsumed = true
        foregroundCatchUpTask = Task { @MainActor [weak self] in
            guard let self else { return }
            self.viewModel.publishAutomaticSyncForegroundCatchUpStarted()
            try? await self.engine.requestRun(reason: .launchCatchUp)
            self.foregroundCatchUpTask = nil
        }
    }

    func noteSceneLeftActive() {
        foregroundOpportunityConsumed = false
        viewModel.noteSceneLeftActive()
        sceneEpoch &+= 1
        engine.sceneLeftActive()
    }

    private func recordExpiredRefresh() async {
        // Run cancellation finalization only. A disabled app cannot bootstrap
        // or submit another request from an already expired grant.
        try? await engine.requestRun(reason: .scheduledRefresh)
    }

    func handleBackgroundRefresh() async {
        // Consuming a grant reconciles its queue synchronously. A cold
        // lookup for the other identifier must never delay this grant.
        await refreshGrant()
    }

    private func hasOnlyFutureWork(_ snapshot: HealthBridgeCompanionViewModel.ProcessingSnapshot) -> Bool {
        snapshot.work == .pending && snapshot.nextDue != nil && snapshot.ready.isEmpty
            && viewModel.automaticSyncSettingsStore.discovery(
                for: .scheduledRefresh, eligible: viewModel.automaticSyncSelectedEligibleTypeCodes(),
                pending: snapshot.pending, now: viewModel.directRetryNow()
            ).isEmpty
    }

    private func refreshGrant() async {
        platform.consumeRefresh()
        guard viewModel.protectedDataAvailable() else { return }
        let scope = viewModel.backgroundRefreshConnectionGeneration
        guard !stopped, viewModel.canRevalidateBackgroundWork else {
            if Task.isCancelled { await recordExpiredRefresh() }
            return
        }
        preparingProcessingGrants += 1
        defer { preparingProcessingGrants -= 1 }
        platform.scheduleRefresh(viewModel)
        let initial = viewModel.directProcessingSnapshot()
        viewModel.stages(.grant, initial.pending)
        guard !stopped, scope == viewModel.backgroundRefreshConnectionGeneration,
              viewModel.canRevalidateBackgroundWork else { return }
        defer { scheduleRetry(scope: scope) }
        if case .held = initial.work { return }
        if hasOnlyFutureWork(initial) { return }
        try? await engine.requestRun(
            reason: .scheduledRefresh,
            bootstrapBeforeRun: true
        )
        if Task.isCancelled { viewModel.noteAutomaticSyncExpiration() }
    }

    func handleDirectProcessing() async -> Bool {
        await processingGrant()
    }

    private func processingGrant() async -> Bool {
        BackgroundRefreshScheduler.noteProcessingRequestConsumed()
        guard viewModel.protectedDataAvailable() else { return false }
        let scope = viewModel.backgroundRefreshConnectionGeneration
        let initial = viewModel.directProcessingSnapshot()
        viewModel.stages(.grant, initial.pending)
        defer { scheduleRetry(scope: scope) }
        guard !stopped, viewModel.canRevalidateBackgroundWork else { return false }
        guard !Task.isCancelled else { return false }
        if initial.work == .unavailable && initial.generation == nil { return false }
        let bootstrap = !viewModel.automaticSyncRuntimeIsReady || initial.work == .unavailable
        if bootstrap {
            // Revalidation can activate the runtime. This grant already owns
            // the upcoming drain, including its final backlog check.
            preparingProcessingGrants += 1
            defer { preparingProcessingGrants -= 1 }
            await viewModel.bootstrap()
        }
        guard viewModel.protectedDataAvailable(), !stopped, !Task.isCancelled, viewModel.automaticSyncRuntimeIsReady else { return false }
        let current = bootstrap ? viewModel.directProcessingSnapshot() : initial
        if let initialGeneration = initial.generation, current.generation != initialGeneration { return false }
        guard scope == viewModel.backgroundRefreshConnectionGeneration else { return false }
        if hasOnlyFutureWork(current) { return true }
        switch current.work {
        case .empty:
            // A previously submitted processing grant can be the first
            // executable opportunity after a locked Mailbox refresh.
            guard viewModel.usesMailboxTransport, viewModel.needsObserverRecovery(scope: scope) else { return true }
        case .unavailable: return false
        case .held(let reason):
            viewModel.noteDirectHold(reason)
            return false
        case .pending: break
        }
        let request = ProcessingRequest(generation: current.generation)
        let id = UUID()
        pendingProcessing[id] = request
        defer { pendingProcessing[id] = nil }
        do {
            try await engine.requestRun(reason: .directProcessing, processingRequestID: id)
        } catch {
            if request.succeeded == nil, Task.isCancelled { viewModel.noteAutomaticSyncExpiration() }
        }
        return request.succeeded ?? false
    }

    func runAutomaticSync(
        reason: AutomaticSyncReason,
        diagnosticRunID: UUID = UUID()
    ) async {
        try? await engine.requestRun(
            reason: reason,
            diagnosticRunID: diagnosticRunID
        )
    }

    func runManualSync() async {
        takingOver = true
        deferObservers(Set(observers.keys))
        await engine.cancelAndWait()
        takingOver = false
        guard !Task.isCancelled else { return }
        try? await engine.requestRun(reason: .manualSync)
    }

    private var hasIndependentOwner: Bool {
        engine.hasGrant || ((engine.includesLaunch || engine.activeReason == .manualSync)
            && viewModel.directApplicationState().active)
    }

    private var observerOwnsEngine: Bool {
        !takingOver && !hasIndependentOwner && engine.activeReason?.observerTypeCodes.isEmpty == false
    }

    // A burst and its drain share one assertion.
    private func acquireAssertion() -> Bool {
        if assertionID != nil { return finishAssertion != nil }
        let id = UUID()
        assertionID = id
        let expire: @MainActor @Sendable () -> Void = { [weak self] in
            self?.expire(id, system: true)
        }
        let finish = platform.beginBackgroundOwner {
            if Thread.isMainThread { MainActor.assumeIsolated { expire() } }
            else { DispatchQueue.main.sync { expire() } }
        }
        guard assertionID == id else {
            finish?()
            return false
        }
        guard let finish else {
            assertionID = nil
            return false
        }
        finishAssertion = finish
        return true
    }

    private func beginOwner(
        cancelOwner: @escaping AutomaticSyncEngine.CancelOwner
    ) -> AutomaticSyncEngine.FinishOwner {
        viewModel.setAutomaticSyncOwnerActive(true)
        if !acquireAssertion(), !hasIndependentOwner {
            cancelOwner()
            viewModel.noteAutomaticSyncExpiration()
        }
        return { @MainActor [weak self] in
            guard let self else { return }
            self.viewModel.setAutomaticSyncOwnerActive(false)
            self.deferObservers(Set(self.observers.keys))
            self.releaseIdleAssertion()
        }
    }

    private func releaseIdleAssertion() {
        if !engine.isRunning && observers.isEmpty { endAssertion() }
    }

    private func endAssertion() {
        assertionID = nil
        cancelDeadline()
        let finish = finishAssertion
        finishAssertion = nil
        finish?()
    }

    private func cancelDeadline() {
        deadlineID = nil
        watchdog?.cancel()
        watchdog = nil
        deadline = nil
    }

    private func expire(_ id: UUID, system: Bool) {
        guard assertionID == id else { return }
        // An observer deadline never owns foreground delivery or Sync Now.
        let cancel = system ? !engine.hasGrant : observerOwnsEngine
        if cancel { engine.expireAssertion() }
        let lanes = Set(observers.values.map(\.lane))
        finishObservers(Set(observers.keys))
        if system || cancel || !engine.isRunning { endAssertion() }
        if !lanes.isEmpty { requestDeferredFallback(scope: viewModel.automaticSyncConnectionGeneration) }
        viewModel.noteAutomaticSyncExpiration()
        viewModel.stages(.expiry, lanes)
    }

    private var deferredFallback: Task<Void, Never>?

    private func requestDeferredFallback(scope: String) {
        guard deferredFallback == nil else { return }
        deferredFallback = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }
            self.deferredFallback = nil
            self.scheduleRetry(scope: scope)
        }
    }

    private func scheduleRetry(scope: String) {
        guard viewModel.protectedDataAvailable(), !stopped, scope == viewModel.automaticSyncConnectionGeneration,
              viewModel.canRevalidateBackgroundWork else { return }
        BackgroundRefreshScheduler.scheduleDirectProcessingIfNeeded(viewModel: viewModel, expectedGeneration: scope)
    }

    private func finishObservers(_ ids: Set<UUID>) {
        for id in ids {
            guard let observer = observers.removeValue(forKey: id) else { continue }
            // No suspension or diagnostic I/O between HealthKit and UIKit.
            acknowledgements.remove(id)
            observer.completion.call()
            observer.resumed.resume(returning: Date())
        }
        if observers.isEmpty { cancelDeadline() }
    }

    func deferObservers(_ ids: Set<UUID>) {
        finishObservers(ids)
        releaseIdleAssertion()
    }

    func resolveObservers(_ generations: [String: Int]) {
        let ids = Set(observers.compactMap { id, observer -> UUID? in
            guard let generation = observer.generation,
                  let covered = generations[observer.lane], generation <= covered else { return nil }
            return id
        })
        finishObservers(ids)
    }

    private func armDeadline(started: TimeInterval, owner: UUID) {
        let now = platform.monotonic()
        let end = min(started + platform.observerLimit, now + viewModel.directApplicationState().remaining)
            - platform.safetyMargin
        guard end > now, !Task.isCancelled else {
            expire(owner, system: false)
            return
        }
        guard end < (deadline ?? .infinity) else { return }
        let token = UUID()
        deadlineID = token
        deadline = end
        watchdog?.cancel()
        let expireOwner: @MainActor @Sendable () -> Void = { [weak self] in
            guard self?.deadlineID == token else { return }
            self?.expire(owner, system: false)
        }
        if let schedule = platform.scheduleDeadline {
            watchdog = schedule(end - now, expireOwner)
        } else {
            acknowledgements.arm(until: end, expire: expireOwner)
        }
    }

    func observe(
        _ type: String, id: UUID, scope: String, enteredAt: TimeInterval? = nil,
        completion: BackgroundObserverAcknowledgement
    ) async -> AutomaticSyncObserverEventAdmission {
        let available = viewModel.protectedDataAvailable()
        guard !stopped else { completion.call(); return .complete(nil) }
        let started = enteredAt ?? platform.monotonic()
        let entry = Date()
        let epoch = observerEpoch
        if platform.scheduleDeadline == nil {
            acknowledgements.add(id, completion, recovery: viewModel.automaticSyncSettingsStore.observerRecovery.ticket(for: scope))
            acknowledgements.arm(until: started + platform.observerLimit - platform.safetyMargin)
        }
        guard scope == viewModel.automaticSyncConnectionGeneration else {
            acknowledgements.remove(id)
            completion.call()
            return .complete(nil)
        }
        let acquired = available && acquireAssertion()
        if acquired, !Task.isCancelled, let owner = assertionID {
            armDeadline(started: started, owner: owner)
        }
        let assertion = Date()
        guard !stopped, epoch == observerEpoch, viewModel.canRevalidateBackgroundWork else {
            acknowledgements.remove(id)
            completion.call()
            releaseIdleAssertion()
            return .complete(nil)
        }
        var dispatched = false
        defer {
            if available, !stopped, epoch == observerEpoch, !engine.isRunning,
               !dispatched || Task.isCancelled, scope == viewModel.automaticSyncConnectionGeneration {
                requestDeferredFallback(scope: scope)
            }
        }
        var generation: Int?
        let admission = viewModel.admitAutomaticSyncObserver(typeCode: type, diagnosticRunID: id) { generation = $0 }
        let admitted = Date()
        // A marker can be visible in defaults even after synchronize failed.
        // Require a confirmed write before either completion path can proceed.
        guard generation != nil || viewModel.automaticSyncSettingsStore.recordMissedObserver(scope: scope) else {
            acknowledgements.withhold(id)
            releaseIdleAssertion()
            viewModel.stage(.admissionFailed, type, at: admitted)
            return admission
        }
        acknowledgements.admitted(id)
        let completedAt = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                observers[id] = Observer(lane: GenericQuantityCoveragePolicy.canonicalTypeCode(for: type),
                    generation: generation, completion: completion, resumed: continuation)
                guard available, acquired, assertionID != nil, !Task.isCancelled,
                      let deadline, platform.monotonic() < deadline,
                      generation != nil, !takingOver, viewModel.automaticSyncRuntimeIsReady else {
                    deferObservers([id])
                    return
                }
                let deferCallback = engine.isRunning && !(observerOwnsEngine && observers.count > 1)
                dispatched = true
                engine.requestRunWithoutWaiting(reason: .observer(typeCode: type), diagnosticRunID: id)
                if deferCallback { deferObservers([id]) }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, self.observers[id] != nil else { return }
                self.deferObservers([id])
                if self.observers.isEmpty && self.observerOwnsEngine { self.engine.expireAssertion() }
            }
        }
        if available, !stopped, epoch == observerEpoch, scope == viewModel.automaticSyncConnectionGeneration {
            // Reconcile the view model's in-memory failure flag after the
            // callback is settled. This helper does not report durability.
            if generation == nil { viewModel.retryObserverRecoveryMarker(scope: scope) }
            viewModel.stage(.observer, type, at: entry)
            viewModel.stage(generation == nil ? .admissionFailed : .admitted, type, at: admitted)
            if acquired { viewModel.stage(.assertion, type, at: assertion) }
            viewModel.stage(.completion, type, at: completedAt)
        }
        return admission
    }

    private func reconcileRegistrations() {
        guard isActivated, viewModel.protectedDataAvailable() else { return }
        #if canImport(HealthKit)
        backgroundDeliveryCoordinator.reconcileRegistrations()
        #endif
    }

    private func startObservers() {
        #if canImport(HealthKit)
        guard platform.healthDataAvailable() else {
            viewModel.publishHealthKitUnavailableForAutomaticSync()
            return
        }
        let healthTypes = viewModel.automaticSyncObserverHealthTypes()
        let expectedConnectionGeneration = viewModel.automaticSyncConnectionGeneration
        let recovery = viewModel.automaticSyncSettingsStore.observerRecovery.ticket(for: expectedConnectionGeneration)
        backgroundDeliveryCoordinator.start(
            healthTypes: healthTypes,
            registrationHandler: { [weak viewModel] typeCode, succeeded in
                viewModel?.noteHealthKitBackgroundDeliveryRegistration(
                    typeCode: typeCode,
                    succeeded: succeeded
                )
            },
            observerEntryHandler: viewModel.automaticSyncObserverEntryHandler(),
            willDeliver: { [acknowledgements, limit = platform.observerLimit - platform.safetyMargin] id, entry, completion in
                let delivery = acknowledgements.delivery(id, completion)
                acknowledgements.add(id, delivery, recovery: recovery)
                acknowledgements.arm(until: entry + limit)
                return delivery
            },
            isCurrent: { [weak self, weak viewModel] in
                guard let self, let viewModel, self.isActivated else { return false }
                return viewModel.automaticSyncObserverIsCurrent(expectedConnectionGeneration: expectedConnectionGeneration)
            },
            observerAdmissionHandler: { [weak self] typeCode, diagnosticRunID, enteredAt, completion in
                guard let self else { completion.call(); return .complete(nil) }
                return await self.observe(typeCode, id: diagnosticRunID, scope: expectedConnectionGeneration,
                                          enteredAt: enteredAt, completion: completion)
            },
            observerCompletionHandler: { [weak viewModel] completedDraft, latency in
                guard viewModel?.automaticSyncConnectionGeneration == expectedConnectionGeneration else { return }
                viewModel?.persistCompletedObserverAutomaticSyncDiagnostic(completedDraft, latency: latency)
            }
        ) { _, _ in nil }
        let observerCount = backgroundDeliveryCoordinator.activeObserverCount
        viewModel.setAutomaticSyncActiveObserverCount(observerCount)
        viewModel.recordAutomaticSyncRegistrationStarted(
            expectedTypeCount: observerCount
        )
        #endif
    }
}
