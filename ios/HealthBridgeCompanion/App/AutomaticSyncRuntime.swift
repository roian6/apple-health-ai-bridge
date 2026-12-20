import Foundation
#if canImport(HealthKit)
import HealthKit
#endif
#if os(iOS)
import UIKit
#endif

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
        var observerLimit: TimeInterval = 20
        var safetyMargin: TimeInterval = 1
        var monotonic: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
        var scheduleDeadline: (TimeInterval, @escaping @MainActor () -> Void) -> Task<Void, Never> = { delay, fire in
            Task { @MainActor in
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                fire()
            }
        }
        #if canImport(HealthKit)
        var healthDataAvailable: () -> Bool = { HKHealthStore.isHealthDataAvailable() }
        var backgroundDeliveryCoordinator = HealthKitBackgroundDeliveryCoordinator()
        #endif
    }

    private let platform: Platform

    private struct Observer {
        let lane: String
        let generation: Int?
        let scope: String
        let completion: BackgroundObserverAcknowledgement
        let resumed: CheckedContinuation<Date, Never>
        var retryConfirmed: Bool?
        var deferred = false
    }

    private var observers: [UUID: Observer] = [:]
    private var assertionID: UUID?
    private var deadlineID: UUID?
    private var takingOver = false
    private var finishAssertion: AutomaticSyncEngine.FinishOwner?
    private var watchdog: Task<Void, Never>?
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
        didSet { launchEpoch = sceneEpoch }
    }
    var launchIsCurrent: Bool { foregroundCatchUpTask == nil || launchEpoch == sceneEpoch }
    private var unlockGeneration: UInt64 = 0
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
        performOpportunity: { @MainActor [weak self, weak viewModel] opportunity, processPendingTypes in
            guard let self, let viewModel else { return }
            defer { self.deferObservers(opportunity.observerIDs) }
            let startingUnlockGeneration = self.unlockGeneration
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
                    processPendingTypes: processPendingTypes
                )
                let outcome = diagnostic.record.runOutcome
                succeeded = outcome == .completed || outcome == .deferred
            }
            // Settle each grant before the owner can start unrelated trailing work.
            if !processing.isEmpty {
                let final = viewModel.directProcessingSnapshot()
                for request in processing {
                    request.succeeded = succeeded && final.generation == request.generation
                        && (final.work == .pending || final.work == .empty)
                }
            }
            guard opportunity.reason != .manualSync else { return }
            // A query that was already running at unlock can report a lock error
            // afterwards. Clear its newly recorded backoff before the owner drains
            // the coalesced trailing opportunity.
            if self.unlockGeneration != startingUnlockGeneration, viewModel.automaticReadWasLocked,
               !Task.isCancelled, viewModel.automaticSyncRuntimeIsReady {
                viewModel.resumeAutomaticReadsAfterUnlock()
                self.requestUnlockRetry()
            }
        },
        startOwner: { @MainActor [weak self] cancelOwner in
            self?.beginOwner(cancelOwner: cancelOwner) ?? {}
        },
        selectReads: { @MainActor [weak viewModel] continuation, pending in
            try viewModel?.selectAutomaticReads(continuation, pending: pending) ?? []
        },
        localBoundary: { [weak self] generations, result in
            self?.resolveObservers(generations, result: result)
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
        guard !stopped, viewModel.canRevalidateBackgroundWork else { return }
        unlockGeneration &+= 1
        viewModel.noteProtectedDataUnlock()
        guard viewModel.automaticSyncRuntimeIsReady else {
            // Protected storage may have prevented launch bootstrap. Rejoin its
            // single flight and let normal activation check all prerequisites.
            scheduleRetry(scope: viewModel.automaticSyncConnectionGeneration)
            retryBootstrapAfterUnlock()
            return
        }
        do {
            let pending = try viewModel.automaticSyncSettingsStore.loadPendingObserverTypeCodeGenerations()
            let snapshot = viewModel.directProcessingSnapshot()
            guard !pending.isEmpty || snapshot.work == .pending || snapshot.work == .unavailable else { return }
        } catch {
            scheduleRetry(scope: viewModel.automaticSyncConnectionGeneration)
            retryBootstrapAfterUnlock()
            return
        }
        let wasLocked = viewModel.automaticReadWasLocked
        viewModel.resumeAutomaticReadsAfterUnlock()
        if wasLocked {
            // A read may have failed during the active catch-up itself. Join
            // its owner with a single trailing pass in that case.
            if foregroundCatchUpTask != nil {
                requestUnlockRetry()
                return
            }
            foregroundOpportunityConsumed = false
        }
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
                self.viewModel.resumeAutomaticReadsAfterUnlock()
                self.foregroundOpportunityConsumed = false
                self.runForegroundCatchUpIfNeeded()
            }
        }
    }

    func continueAfterUploads() {
        guard !stopped, !takingOver, viewModel.directApplicationState().active,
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

    private func shouldWaitForRetry(_ snapshot: HealthBridgeCompanionViewModel.ProcessingSnapshot) -> Bool {
        guard snapshot.work == .pending, snapshot.nextDue != nil, snapshot.ready.isEmpty else { return false }
        return viewModel.automaticReadWasLocked || viewModel.automaticSyncSettingsStore.staleCandidates(
            for: .scheduledRefresh, eligible: viewModel.automaticSyncSelectedEligibleTypeCodes(),
            pending: snapshot.pending, now: Date()
        ).isEmpty
    }

    private func refreshGrant() async {
        platform.consumeRefresh()
        let scope = viewModel.backgroundRefreshConnectionGeneration
        guard !stopped, viewModel.canRevalidateBackgroundWork else {
            if Task.isCancelled { await recordExpiredRefresh() }
            return
        }
        reconcileRegistrations()
        platform.scheduleRefresh(viewModel)
        let initial = viewModel.directProcessingSnapshot()
        viewModel.stages(.grant, initial.pending)
        guard !stopped, scope == viewModel.backgroundRefreshConnectionGeneration,
              viewModel.canRevalidateBackgroundWork else { return }
        defer { scheduleRetry(scope: scope) }
        if case .held = initial.work { return }
        if shouldWaitForRetry(initial) { return }
        preparingProcessingGrants += 1
        defer { preparingProcessingGrants -= 1 }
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
        let scope = viewModel.backgroundRefreshConnectionGeneration
        let initial = viewModel.directProcessingSnapshot()
        viewModel.stages(.grant, initial.pending)
        defer { scheduleRetry(scope: scope) }
        guard !stopped, viewModel.canRevalidateBackgroundWork else { return false }
        guard !Task.isCancelled else { return false }
        if initial.work == .unavailable && initial.generation == nil { return false }
        if !viewModel.automaticSyncRuntimeIsReady || initial.work == .unavailable {
            // Revalidation can activate the runtime. This grant already owns
            // the upcoming drain, including its final backlog check.
            preparingProcessingGrants += 1
            defer { preparingProcessingGrants -= 1 }
            await viewModel.bootstrap()
        }
        guard !stopped, !Task.isCancelled, viewModel.automaticSyncRuntimeIsReady else { return false }
        reconcileRegistrations()
        let current = viewModel.directProcessingSnapshot()
        if let initialGeneration = initial.generation, current.generation != initialGeneration { return false }
        guard scope == viewModel.backgroundRefreshConnectionGeneration else { return false }
        if shouldWaitForRetry(current) { return true }
        switch current.work {
        case .empty: return true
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

    // A failed admission or a follower can need a lease solely to confirm a
    // retry. The engine adopts that same assertion if it starts in the interim.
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
        viewModel.noteAutomaticSyncExpiration()
        viewModel.stages(.expiry, lanes)
    }

    private func scheduleRetry(scope: String) {
        guard !stopped, scope == viewModel.automaticSyncConnectionGeneration,
              viewModel.canRevalidateBackgroundWork else { return }
        platform.scheduleRefresh(viewModel)
        BackgroundRefreshScheduler.scheduleDirectProcessingIfNeeded(viewModel: viewModel, expectedGeneration: scope)
    }

    private func finishObservers(_ ids: Set<UUID>) {
        for id in ids {
            guard let observer = observers.removeValue(forKey: id) else { continue }
            // No suspension or diagnostic I/O between HealthKit and UIKit.
            observer.completion.call()
            observer.resumed.resume(returning: Date())
        }
        if observers.isEmpty { cancelDeadline() }
    }

    private func deferObservers(_ ids: Set<UUID>) {
        for id in ids {
            guard let record = observers[id] else { continue }
            if record.retryConfirmed == nil {
                observers[id]?.deferred = true
            } else {
                finishObservers([id])
            }
        }
        releaseIdleAssertion()
    }

    private func retrySettled(_ id: UUID, confirmed: Bool) {
        guard let record = observers[id] else { return }
        observers[id]?.retryConfirmed = confirmed
        if record.deferred { deferObservers([id]) }
    }

    private func resolveObservers(_ generations: [String: Int], result: AutomaticSyncTypeResult) {
        let ids = Set(observers.compactMap { id, observer -> UUID? in
            guard observer.scope == viewModel.automaticSyncConnectionGeneration,
                  let generation = observer.generation,
                  let covered = generations[observer.lane], generation <= covered else { return nil }
            return id
        })
        if result.upload == .sealed || result.coverage == .eligible {
            finishObservers(ids)
        } else {
            deferObservers(ids)
        }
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
        watchdog = platform.scheduleDeadline(end - now) { [weak self] in
            guard self?.deadlineID == token else { return }
            self?.expire(owner, system: false)
        }
    }

    func observe(
        _ type: String, id: UUID, scope: String, enteredAt: TimeInterval? = nil,
        completion: BackgroundObserverAcknowledgement
    ) async -> AutomaticSyncObserverEventAdmission {
        guard !stopped, scope == viewModel.automaticSyncConnectionGeneration,
              viewModel.canRevalidateBackgroundWork else {
            completion.call()
            return .complete(nil)
        }
        let epoch = observerEpoch
        let started = enteredAt ?? platform.monotonic()
        let entry = Date()
        var generation: Int?
        let admission = viewModel.admitAutomaticSyncObserver(typeCode: type, diagnosticRunID: id) { generation = $0 }
        let admitted = Date()
        var acquired = false
        var assertion = admitted
        let completedAt = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                observers[id] = Observer(lane: GenericQuantityCoveragePolicy.canonicalTypeCode(for: type),
                    generation: generation, scope: scope, completion: completion, resumed: continuation)
                acquired = acquireAssertion()
                assertion = Date()
                // A scheduled wake cannot recover a missing dirty generation.
                // Retry the fallback once while there is still time, even if
                // the scheduler confirms immediately or never calls back.
                if generation == nil, !Task.isCancelled,
                   platform.monotonic() + platform.safetyMargin < started + platform.observerLimit,
                   viewModel.directApplicationState().remaining > platform.safetyMargin {
                    viewModel.retryObserverRecoveryMarker(scope: scope)
                }
                BackgroundRefreshScheduler.armObserverRetry(viewModel: viewModel, scope: scope) { [weak self] confirmed in
                    self?.retrySettled(id, confirmed: confirmed)
                }
                guard acquired, let owner = assertionID else {
                    finishObservers([id])
                    return
                }
                armDeadline(started: started, owner: owner)
                guard observers[id] != nil else { return }
                guard generation != nil, !takingOver, viewModel.automaticSyncRuntimeIsReady else {
                    deferObservers([id])
                    return
                }
                // Queue the new snapshot even when the callback must not wait
                // behind a grant, foreground HTTP or an already settled observer.
                let deferCallback = engine.isRunning && !(observerOwnsEngine && observers.count > 1)
                engine.requestRunWithoutWaiting(reason: .observer(typeCode: type), diagnosticRunID: id)
                if deferCallback { deferObservers([id]) }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.deferObservers([id]) }
        }
        if !stopped, epoch == observerEpoch, scope == viewModel.automaticSyncConnectionGeneration {
            viewModel.stage(.observer, type, at: entry)
            viewModel.stage(generation == nil ? .admissionFailed : .admitted, type, at: admitted)
            if acquired { viewModel.stage(.assertion, type, at: assertion) }
            viewModel.stage(.completion, type, at: completedAt)
        }
        return admission
    }

    private func reconcileRegistrations() {
        #if os(iOS)
        if viewModel.automaticReadWasLocked, UIApplication.shared.isProtectedDataAvailable {
            viewModel.resumeAutomaticReadsAfterUnlock()
        }
        #endif
        guard isActivated else { return }
        #if canImport(HealthKit)
        viewModel.prepareAutomaticSyncRegistrationReconciliation(
            expectedTypeCount: backgroundDeliveryCoordinator.activeObserverCount
        )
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
        backgroundDeliveryCoordinator.start(
            healthTypes: healthTypes,
            registrationHandler: { [weak viewModel] typeCode, succeeded in
                viewModel?.noteHealthKitBackgroundDeliveryRegistration(
                    typeCode: typeCode,
                    succeeded: succeeded
                )
            },
            observerEntryHandler: viewModel.automaticSyncObserverEntryHandler(),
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
