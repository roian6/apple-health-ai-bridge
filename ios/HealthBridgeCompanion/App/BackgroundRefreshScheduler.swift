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

    static func noteProcessingRequestConsumed() {
        processing.requestWasConsumed()
    }

    #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
    static var submitProcessingForTesting: ((BGProcessingTaskRequest) throws -> Void)?
    #endif

    /// Ask only when a Direct backlog survives inline drain. Submission is
    /// optional and never replaces a file task or changes its ownership.
    static func scheduleDirectProcessingIfNeeded(
        viewModel: HealthBridgeCompanionViewModel, expectedGeneration: String? = nil
    ) {
        #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        guard let submitProcessingForTesting else { return }
        #endif
        let snapshot = viewModel.directProcessingSnapshot()
        if let expectedGeneration, let current = snapshot.generation, current != expectedGeneration { return }
        switch snapshot.work {
        case .empty: return
        case .held(let reason):
            viewModel.noteDirectHold(reason)
            return
        case .unavailable, .pending: break
        }
        let request = BGProcessingTaskRequest(identifier: processingID)
        request.requiresNetworkConnectivity = true
        request.earliestBeginDate = HealthBridgeBackgroundSync.nextEarliestBeginDate(enabled: true, now: Date())
        do {
            try processing.submitIfNeeded(generation: snapshot.generation) {
                #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
                try submitProcessingForTesting(request)
                #else
                try BGTaskScheduler.shared.submit(request)
                #endif
                viewModel.noteDirectProcessingSchedule(submitted: true)
            }
        } catch {
            viewModel.noteDirectProcessingSchedule(submitted: false)
        }
    }

    static func noteRequestConsumed() {
        requests.requestWasConsumed()
    }

    static func cancelPendingRefresh() {
        requests.invalidate()
        processing.invalidate()
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: processingID)
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: HealthBridgeBackgroundSync.appRefreshIdentifier)
    }

    static func scheduleNextRefreshIfNeeded(
        viewModel: HealthBridgeCompanionViewModel,
        now: Date = Date()
    ) {
        guard viewModel.backgroundRefreshSchedulingAdmissionIsOpen else {
            return
        }
        guard viewModel.backgroundSyncEnabled else {
            return
        }
        guard viewModel.canSendConnectionTest else {
            viewModel.noteBackgroundRefreshSchedulingSkipped()
            return
        }
        guard let earliestBeginDate = HealthBridgeBackgroundSync.nextEarliestBeginDate(
            enabled: true,
            now: now
        ) else {
            return
        }

        let request = BGAppRefreshTaskRequest(identifier: HealthBridgeBackgroundSync.appRefreshIdentifier)
        request.earliestBeginDate = earliestBeginDate
        do {
            try requests.submitIfNeeded(generation: viewModel.backgroundRefreshConnectionGeneration) {
                try BGTaskScheduler.shared.submit(request)
                viewModel.noteBackgroundRefreshScheduled(earliestBeginDate: earliestBeginDate)
            }
        } catch {
            viewModel.noteBackgroundRefreshScheduleFailed(error)
        }
    }
}
