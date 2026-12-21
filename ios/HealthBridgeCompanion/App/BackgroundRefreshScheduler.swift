import BackgroundTasks
import Foundation

@MainActor
enum BackgroundRefreshScheduler {
    private static let requests = BackgroundRefreshRequestCoalescer()
    private static let processing = BackgroundRefreshRequestCoalescer()
    private static let processingID = HealthBridgeAppIdentity.bundleIdentifier + ".direct-processing"

    static func registerDirectProcessing(runtime: AutomaticSyncRuntime) {
        #if !HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        BGTaskScheduler.shared.register(forTaskWithIdentifier: processingID, using: .main) { task in
            let work = Task { @MainActor in
                let succeeded = await runtime.handleDirectProcessing()
                task.setTaskCompleted(success: succeeded)
            }
            task.expirationHandler = { work.cancel() }
        }
        #endif
    }

    private static var scheduled: Task<Void, Never>?
    private static var ticket = UUID()
    private static let refreshID = HealthBridgeBackgroundSync.appRefreshIdentifier

    private static func supersedePlan() {
        ticket = UUID()
        scheduled?.cancel()
        scheduled = nil
    }

    static func noteProcessingRequestConsumed() {
        supersedePlan()
        processing.requestWasConsumed()
    }

    static func noteRequestConsumed() {
        supersedePlan()
        requests.requestWasConsumed()
    }

    static func cancelPendingRefresh() {
        supersedePlan()
        requests.invalidate()
        processing.invalidate()
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: processingID)
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: refreshID)
    }

    #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
    static var submitProcessingForTesting: ((BGProcessingTaskRequest) throws -> Void)?
    static var submitRefreshForTesting: ((BGAppRefreshTaskRequest) throws -> Void)?
    static var pendingForTesting: ((String) async -> (Date?, Bool))?

    static func simulateColdLaunch() {
        supersedePlan()
        processing.invalidate()
        requests.invalidate()
    }

    static func finishSubmissions() async {
        while let scheduled { await scheduled.value }
    }
    #endif

    static func scheduleNextRefreshIfNeeded(viewModel: HealthBridgeCompanionViewModel, now: Date? = nil) {
        // A consumed grant reconciles its final backlog at exit.
        guard !viewModel.grantWillReconcileFallback else { return }
        scheduleDirectProcessingIfNeeded(viewModel: viewModel, now: now)
    }

    // Both system identifiers share one decision. A newer backlog change
    // invalidates an outstanding system lookup before it can submit.
    static func scheduleDirectProcessingIfNeeded(
        viewModel: HealthBridgeCompanionViewModel, expectedGeneration: String? = nil, now: Date? = nil
    ) {
        #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        guard submitProcessingForTesting != nil || submitRefreshForTesting != nil else { return }
        #endif
        guard viewModel.protectedDataAvailable(), viewModel.canRevalidateBackgroundWork else { return }
        let scope = viewModel.backgroundRefreshConnectionGeneration
        guard expectedGeneration == nil || expectedGeneration == scope else { return }
        supersedePlan()
        let current = ticket
        scheduled = Task { @MainActor [weak viewModel] in
            defer { if current == ticket { scheduled = nil } }
            guard current == ticket, let viewModel, viewModel.protectedDataAvailable() else { return }
            let pending = await pendingRequests()
            guard current == ticket, viewModel.protectedDataAvailable(),
                  scope == viewModel.backgroundRefreshConnectionGeneration else { return }
            await viewModel.prepareRetrySummary()
            guard current == ticket, viewModel.protectedDataAvailable(), viewModel.canRevalidateBackgroundWork,
                  scope == viewModel.backgroundRefreshConnectionGeneration else { return }
            reconcile(viewModel, scope: scope, now: now ?? viewModel.directRetryNow(), pending: pending)
        }
    }

    private typealias Pending = [String: (Date?, Bool)]

    private static func pendingRequests() async -> Pending {
        guard !processing.reconciled || !requests.reconciled else { return [:] }
        #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        guard let pendingForTesting else { return [:] }
        var result: Pending = [:]
        if !requests.reconciled { result[refreshID] = await pendingForTesting(refreshID) }
        if !processing.reconciled && !Task.isCancelled { result[processingID] = await pendingForTesting(processingID) }
        return result
        #else
        var result: Pending = [:]
        for request in await BGTaskScheduler.shared.pendingTaskRequests() {
            result[request.identifier] = (request.earliestBeginDate ?? .distantPast,
                (request as? BGProcessingTaskRequest)?.requiresNetworkConnectivity ?? false)
        }
        return result
        #endif
    }

    private static func reconcile(_ viewModel: HealthBridgeCompanionViewModel, scope: String, now: Date, pending: Pending) {
        let summary = viewModel.directProcessingSnapshot()
        if case .held(let reason) = summary.work { return viewModel.noteDirectHold(reason) }
        let longRecovery = summary.sealed || summary.accepted || summary.recovery || summary.orphanSleep
            || summary.revalidateSleep || summary.work == .unavailable
        if !longRecovery {
            guard summary.generation != nil || viewModel.usesMailboxTransport else { return }
            if viewModel.backgroundRefreshSchedulingAdmissionIsOpen && !viewModel.canSendConnectionTest {
                return viewModel.noteBackgroundRefreshSchedulingSkipped()
            }
        }
        let identifier = longRecovery ? processingID : refreshID
        let queue = longRecovery ? processing : requests
        let network = longRecovery && summary.needsNetwork
        let minimum = now.addingTimeInterval(HealthBridgeBackgroundSync.defaultMinimumInterval)
        guard viewModel.canRevalidateBackgroundWork, scope == viewModel.backgroundRefreshConnectionGeneration else { return }
        do {
            try queue.reconcile(generation: scope, proposed: max(minimum, summary.nextDue ?? minimum),
                                requiresNetwork: network, existing: pending[identifier]?.0,
                                existingNetwork: pending[identifier]?.1 ?? false) { date in
                if longRecovery {
                    let request = BGProcessingTaskRequest(identifier: identifier)
                    request.requiresNetworkConnectivity = network
                    request.earliestBeginDate = date
                    #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
                    guard let submitProcessingForTesting else { throw CancellationError() }
                    try submitProcessingForTesting(request)
                    #else
                    try BGTaskScheduler.shared.submit(request)
                    #endif
                    viewModel.noteDirectProcessingSchedule(submitted: true)
                } else {
                    let request = BGAppRefreshTaskRequest(identifier: identifier)
                    request.earliestBeginDate = date
                    #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
                    guard let submitRefreshForTesting else { throw CancellationError() }
                    try submitRefreshForTesting(request)
                    #else
                    try BGTaskScheduler.shared.submit(request)
                    #endif
                    viewModel.noteBackgroundRefreshScheduled(earliestBeginDate: date)
                }
                viewModel.stages(.submission, summary.pending)
            }
            // Do not discard an earlier fallback until its replacement exists.
            let other = longRecovery ? requests : processing
            #if !HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: longRecovery ? refreshID : processingID)
            #endif
            other.requestWasConsumed()
        } catch {
            if error is CancellationError { return }
            if longRecovery { viewModel.noteDirectProcessingSchedule(submitted: false) }
            else { viewModel.noteBackgroundRefreshScheduleFailed(error) }
        }
    }
}
