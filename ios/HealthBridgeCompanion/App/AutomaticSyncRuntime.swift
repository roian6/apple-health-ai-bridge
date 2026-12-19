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
        let generation: Int
        let scope: String
        let finish: @MainActor () -> Void
    }

    private var observers: [UUID: Observer] = [:]
    private var assertionID: UUID?
    private var finishAssertion: AutomaticSyncEngine.FinishOwner?
    private var watchdog: Task<Void, Never>?
    private var deadline: TimeInterval?
    private var stopped = false
    private var isActivated = false
    private var hasActivatedReadyWork = false
    private var foregroundOpportunityConsumed = false
    private var foregroundCatchUpTask: Task<Void, Never>?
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
        canStartAutomaticRead: { [weak self] in
            guard let self, self.viewModel.canStartDirectRead else { return false }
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
        startObservers(allowBeforeBootstrap: true)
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
            startObservers(allowBeforeBootstrap: false)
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
    }

    private func recordExpiredRefresh() async {
        // Run cancellation finalization only. A disabled app cannot bootstrap
        // or submit another request from an already expired grant.
        try? await engine.requestRun(reason: .scheduledRefresh)
    }

    func handleBackgroundRefresh() async {
        await refreshGrant()
        await BackgroundRefreshScheduler.finishSubmissions()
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
        await BackgroundRefreshScheduler.finishSubmissions()
        guard !stopped, scope == viewModel.backgroundRefreshConnectionGeneration,
              viewModel.canRevalidateBackgroundWork else { return }
        defer { scheduleRetry(scope: scope) }
        if case .held = initial.work { return }
        if initial.work == .pending, initial.nextDue != nil { return }
        preparingProcessingGrants += 1
        defer { preparingProcessingGrants -= 1 }
        try? await engine.requestRun(
            reason: .scheduledRefresh,
            bootstrapBeforeRun: true
        )
        if Task.isCancelled { viewModel.noteAutomaticSyncExpiration() }
    }

    func handleDirectProcessing() async -> Bool {
        let result = await processingGrant()
        await BackgroundRefreshScheduler.finishSubmissions()
        return result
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
        if !viewModel.automaticSyncRuntimeIsReady {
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
        if current.work == .pending, current.nextDue != nil { return true }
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
        deferObservers(Set(observers.keys))
        await engine.cancelAndWait()
        guard !Task.isCancelled else { return }
        try? await engine.requestRun(reason: .manualSync)
    }

    private func beginOwner(
        cancelOwner: @escaping AutomaticSyncEngine.CancelOwner
    ) -> AutomaticSyncEngine.FinishOwner {
        viewModel.setAutomaticSyncOwnerActive(true)
        let id = UUID()
        assertionID = id
        finishAssertion = platform.beginBackgroundOwner { [weak self] in
            cancelOwner()
            Task { @MainActor in self?.expire(id) }
        }
        if finishAssertion == nil {
            cancelOwner()
            expire(id)
        }
        return { @MainActor [weak self] in
            guard let self else { return }
            self.viewModel.setAutomaticSyncOwnerActive(false)
            guard self.assertionID == id else { return }
            self.deferObservers(Set(self.observers.keys))
            self.endAssertion()
        }
    }

    private func endAssertion() {
        assertionID = nil
        watchdog?.cancel()
        watchdog = nil
        deadline = nil
        let finish = finishAssertion
        finishAssertion = nil
        finish?()
    }

    private func expire(_ id: UUID) {
        guard assertionID == id else { return }
        engine.cancelActiveOwner()
        viewModel.noteAutomaticSyncExpiration()
        for record in observers.values { viewModel.stage(.expiry, record.lane) }
        deferObservers(Set(observers.keys))
        endAssertion()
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
            observer.finish()
        }
        if observers.isEmpty {
            watchdog?.cancel()
            watchdog = nil
            deadline = nil
        }
    }

    private func deferObservers(_ ids: Set<UUID>) {
        let pending = ids.compactMap { observers[$0] }
        if let first = pending.first { scheduleRetry(scope: first.scope) }
        finishObservers(ids)
    }

    private func resolveObservers(_ generations: [String: Int], result: AutomaticSyncTypeResult) {
        let ids = Set(observers.compactMap { id, observer -> UUID? in
            guard observer.scope == viewModel.automaticSyncConnectionGeneration,
                  let covered = generations[observer.lane], observer.generation <= covered else { return nil }
            return id
        })
        if result.upload == .sealed || result.coverage == .eligible {
            finishObservers(ids)
        } else {
            deferObservers(ids)
        }
    }

    // The admission call and attachment happen in one main-actor turn. A
    // follower joins the assertion even when its trigger is coalesced away.
    func observe(_ type: String, id: UUID, scope: String, enteredAt: TimeInterval? = nil) async -> AutomaticSyncObserverEventAdmission {
        guard !stopped, scope == viewModel.automaticSyncConnectionGeneration,
              viewModel.canRevalidateBackgroundWork else { return .complete(nil) }
        let started = enteredAt ?? platform.monotonic()
        viewModel.stage(.observer, type)
        var generation: Int?
        let admission = viewModel.admitAutomaticSyncObserver(typeCode: type, diagnosticRunID: id) { generation = $0 }
        guard let generation else {
            let temporary = assertionID == nil ? platform.beginBackgroundOwner({}) : nil
            scheduleRetry(scope: scope)
            temporary?()
            return admission
        }
        viewModel.stage(.admitted, type)
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                observers[id] = Observer(lane: GenericQuantityCoveragePolicy.canonicalTypeCode(for: type),
                    generation: generation, scope: scope, finish: { continuation.resume() })
                engine.requestRunWithoutWaiting(reason: .observer(typeCode: type), diagnosticRunID: id)
                guard let owner = assertionID, finishAssertion != nil else {
                    deferObservers([id])
                    return
                }
                viewModel.stage(.assertion, type)
                let now = platform.monotonic()
                let end = min(started + platform.observerLimit, now + viewModel.directApplicationState().remaining)
                    - platform.safetyMargin
                guard end > now, !Task.isCancelled else {
                    expire(owner)
                    return
                }
                guard end < (deadline ?? .infinity) else { return }
                deadline = end
                watchdog?.cancel()
                watchdog = platform.scheduleDeadline(end - now) { [weak self] in
                    guard self?.deadline == end else { return }
                    self?.expire(owner)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.deferObservers([id]) }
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

    private func startObservers(allowBeforeBootstrap: Bool) {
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
                return viewModel.automaticSyncObserverIsCurrent(
                    expectedConnectionGeneration: expectedConnectionGeneration,
                    allowBeforeBootstrap: allowBeforeBootstrap
                )
            },
            observerAdmissionHandler: { [weak self] typeCode, diagnosticRunID, enteredAt in
                guard let self else { return .complete(nil) }
                return await self.observe(typeCode, id: diagnosticRunID, scope: expectedConnectionGeneration, enteredAt: enteredAt)
            },
            observerCompletionHandler: { [weak viewModel] completedDraft, latency in
                guard viewModel?.automaticSyncConnectionGeneration == expectedConnectionGeneration else { return }
                viewModel?.persistCompletedObserverAutomaticSyncDiagnostic(completedDraft, latency: latency)
            }
        ) { [weak viewModel] typeCode, _ in
            if viewModel?.automaticSyncConnectionGeneration == expectedConnectionGeneration {
                viewModel?.stage(.completion, typeCode)
            }
            return nil
        }
        let observerCount = backgroundDeliveryCoordinator.activeObserverCount
        viewModel.setAutomaticSyncActiveObserverCount(observerCount)
        viewModel.recordAutomaticSyncRegistrationStarted(
            expectedTypeCount: observerCount
        )
        #endif
    }
}
