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
        var beginBackgroundOwner: AutomaticSyncEngine.StartOwner = { cancelOwner in
            #if os(iOS)
            let identifier = UIApplication.shared.beginBackgroundTask(
                withName: "HealthBridge automatic sync",
                expirationHandler: cancelOwner
            )
            return {
                guard identifier != .invalid else { return }
                UIApplication.shared.endBackgroundTask(identifier)
            }
            #else
            return {}
            #endif
        }
        #if canImport(HealthKit)
        var healthDataAvailable: () -> Bool = { HKHealthStore.isHealthDataAvailable() }
        var backgroundDeliveryCoordinator = HealthKitBackgroundDeliveryCoordinator()
        #endif
    }

    private let platform: Platform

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
        canStartAutomaticRead: { [weak viewModel] in viewModel?.canStartDirectRead == true }
    )

    init(viewModel: HealthBridgeCompanionViewModel, platform: Platform? = nil) {
        self.viewModel = viewModel
        self.platform = platform ?? Platform()
    }

    func prepareForBackgroundLaunch() {
        guard viewModel.automaticSyncLaunchPreparationIsAllowed else { return }
        platform.setUploadAdmission(viewModel.automaticSyncRuntimeIsReady)
        isActivated = true
        startObservers(allowBeforeBootstrap: true)
        platform.scheduleRefresh(viewModel)
    }

    func activateIfReady(scheduleOutbox: Bool = true) {
        guard viewModel.automaticSyncRuntimeIsReady else { return }
        platform.setUploadAdmission(true)
        guard !hasActivatedReadyWork else { return }
        hasActivatedReadyWork = true
        if !isActivated {
            isActivated = true
            startObservers(allowBeforeBootstrap: false)
        }
        platform.scheduleRefresh(viewModel)
        runForegroundCatchUpIfNeeded()
        // Give an admitted Direct catch-up first use of the execution window.
        if scheduleOutbox, viewModel.usesMailboxTransport || foregroundCatchUpTask == nil {
            viewModel.schedulePendingBackgroundOutboxUploadsIfAllowed()
        }
    }

    func suspendUploadAdmission() {
        platform.setUploadAdmission(false)
    }

    func stopAdmission() {
        platform.setUploadAdmission(false)
        isActivated = false
        hasActivatedReadyWork = false
        foregroundOpportunityConsumed = false
        foregroundCatchUpTask?.cancel()
        foregroundCatchUpTask = nil
        engine.cancelActiveOwner()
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
        guard viewModel.automaticSyncLaunchPreparationIsAllowed else { return }
        unlockGeneration &+= 1
        viewModel.noteProtectedDataUnlock()
        guard viewModel.automaticSyncRuntimeIsReady else {
            // Protected storage may have prevented launch bootstrap. Rejoin its
            // single flight and let normal activation check all prerequisites.
            Task { @MainActor [weak viewModel] in await viewModel?.bootstrap() }
            return
        }
        guard !viewModel.automaticSyncSettingsStore.pendingObserverTypeCodes.isEmpty else { return }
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

    func handleBackgroundRefresh() async {
        platform.consumeRefresh()
        defer { BackgroundRefreshScheduler.scheduleDirectProcessingIfNeeded(viewModel: viewModel) }
        reconcileRegistrations()
        try? await engine.requestRun(
            reason: .scheduledRefresh,
            bootstrapBeforeRun: true
        )
        platform.scheduleRefresh(viewModel)
        if Task.isCancelled { viewModel.noteAutomaticSyncExpiration() }
    }

    func handleDirectProcessing() async -> Bool {
        BackgroundRefreshScheduler.noteProcessingRequestConsumed()
        let initial = viewModel.directProcessingSnapshot()
        defer {
            BackgroundRefreshScheduler.scheduleDirectProcessingIfNeeded(
                viewModel: viewModel, expectedGeneration: initial.generation
            )
        }
        guard !Task.isCancelled else { return false }
        if initial.work == .unavailable && initial.generation == nil { return false }
        if !viewModel.automaticSyncRuntimeIsReady {
            // Revalidation can activate the runtime. This grant already owns
            // the upcoming drain, including its final backlog check.
            preparingProcessingGrants += 1
            defer { preparingProcessingGrants -= 1 }
            await viewModel.bootstrap()
        }
        guard !Task.isCancelled, viewModel.automaticSyncRuntimeIsReady else { return false }
        let current = viewModel.directProcessingSnapshot()
        if let initialGeneration = initial.generation, current.generation != initialGeneration { return false }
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
        await engine.cancelAndWait()
        guard !Task.isCancelled else { return }
        try? await engine.requestRun(reason: .manualSync)
    }

    private func beginOwner(
        cancelOwner: @escaping AutomaticSyncEngine.CancelOwner
    ) -> AutomaticSyncEngine.FinishOwner {
        viewModel.setAutomaticSyncOwnerActive(true)
        let finishBackgroundOwner = platform.beginBackgroundOwner { [weak viewModel] in
            cancelOwner()
            Task { @MainActor in viewModel?.noteAutomaticSyncExpiration() }
        }
        return { @MainActor [weak self] in
            self?.viewModel.setAutomaticSyncOwnerActive(false)
            finishBackgroundOwner()
        }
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
            observerAdmissionHandler: { [weak viewModel] typeCode, diagnosticRunID in
                guard let viewModel else { return .complete(nil) }
                return viewModel.admitAutomaticSyncObserver(
                    typeCode: typeCode,
                    diagnosticRunID: diagnosticRunID
                )
            },
            observerCompletionHandler: { [weak viewModel] completedDraft, latency in
                viewModel?.persistCompletedObserverAutomaticSyncDiagnostic(
                    completedDraft,
                    latency: latency
                )
            }
        ) { [weak self] typeCode, diagnosticRunID in
            self?.engine.requestRunWithoutWaiting(
                reason: .observer(typeCode: typeCode),
                diagnosticRunID: diagnosticRunID
            )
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
