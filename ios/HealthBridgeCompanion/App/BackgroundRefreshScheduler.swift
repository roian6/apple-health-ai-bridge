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
    static var submitRefreshForTesting: ((BGAppRefreshTaskRequest) throws -> Void)?
    static var pendingForTesting: ((String) async -> (Date?, Bool))?

    static func simulateColdLaunch() {
        processing.invalidate()
        requests.invalidate()
    }

    // Test teardown can drain injected lookups after releasing their gates.
    private static var submissions: [UUID: Task<Void, Never>] = [:]

    static func finishSubmissions() async {
        for task in Array(submissions.values) { await task.value }
    }
    #endif

    private static func arrange(
        _ queue: BackgroundRefreshRequestCoalescer, identifier: String,
        viewModel: HealthBridgeCompanionViewModel, proposed: Date, network: Bool,
        settled: @escaping @MainActor (Bool) -> Void,
        submit: @escaping @MainActor (Date) throws -> Void, failed: @escaping @MainActor (Error) -> Void
    ) {
        let epoch = queue.epoch
        let scope = viewModel.backgroundRefreshConnectionGeneration
        let reconcile = { @MainActor (existing: Date?, existingNetwork: Bool) in
            guard queue.epoch == epoch, viewModel.canRevalidateBackgroundWork,
                  viewModel.backgroundRefreshConnectionGeneration == scope else { return settled(false) }
            do {
                try queue.reconcile(generation: scope, proposed: proposed, requiresNetwork: network,
                                    existing: existing, existingNetwork: existingNetwork, submit: submit)
                settled(true)
            } catch {
                failed(error)
                settled(false)
            }
        }
        // After this process has a confirmed request (or consumes one),
        // subsequent deferrals can commit synchronously before relinquishing
        // the observer assertion. Only a cold process must query the system.
        if queue.reconciled {
            reconcile(nil, false)
            return
        }
        #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        guard let pendingForTesting else {
            reconcile(nil, false)
            return
        }
        let id = UUID()
        submissions[id] = Task { @MainActor in
            defer { submissions[id] = nil }
            let existing = await pendingForTesting(identifier)
            reconcile(existing.0, existing.1)
        }
        #else
        Task { @MainActor in
            let pending = await BGTaskScheduler.shared.pendingTaskRequests()
            let existing = pending.first { $0.identifier == identifier }
            reconcile(existing.map { $0.earliestBeginDate ?? .distantPast },
                      (existing as? BGProcessingTaskRequest)?.requiresNetworkConnectivity ?? false)
        }
        #endif
    }

    // Either a matching earlier request or a successful submission is a
    // confirmed retry. The observer owner independently enforces its deadline.
    static func armObserverRetry(
        viewModel: HealthBridgeCompanionViewModel, scope: String,
        settled: @escaping @MainActor (Bool) -> Void
    ) {
        var outstanding = 2
        let result = { @MainActor (confirmed: Bool) in
            guard outstanding > 0 else { return }
            outstanding = confirmed ? 0 : outstanding - 1
            if outstanding == 0 { settled(confirmed) }
        }
        scheduleNextRefreshIfNeeded(viewModel: viewModel, settled: result)
        scheduleDirectProcessingIfNeeded(viewModel: viewModel, expectedGeneration: scope, settled: result)
    }

    static func scheduleDirectProcessingIfNeeded(
        viewModel: HealthBridgeCompanionViewModel, expectedGeneration: String? = nil,
        settled: @escaping @MainActor (Bool) -> Void = { _ in }
    ) {
        #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        guard let submitProcessingForTesting else { return settled(false) }
        #endif
        guard viewModel.canRevalidateBackgroundWork else { return settled(false) }
        let snapshot = viewModel.directProcessingSnapshot()
        if let expectedGeneration, expectedGeneration != viewModel.backgroundRefreshConnectionGeneration { return settled(false) }
        switch snapshot.work {
        case .empty: return settled(false)
        case .held(let reason):
            viewModel.noteDirectHold(reason)
            return settled(false)
        case .unavailable, .pending: break
        }
        let minimum = viewModel.directRetryNow().addingTimeInterval(HealthBridgeBackgroundSync.defaultMinimumInterval)
        arrange(processing, identifier: processingID, viewModel: viewModel,
                proposed: max(minimum, snapshot.nextDue ?? minimum), network: snapshot.needsNetwork, settled: settled) { date in
            let request = BGProcessingTaskRequest(identifier: processingID)
            request.requiresNetworkConnectivity = snapshot.needsNetwork
            request.earliestBeginDate = date
            #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
            try submitProcessingForTesting(request)
            #else
            try BGTaskScheduler.shared.submit(request)
            #endif
            viewModel.stages(.submission, snapshot.pending)
            viewModel.noteDirectProcessingSchedule(submitted: true)
        } failed: { _ in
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
        now: Date = Date(),
        settled: @escaping @MainActor (Bool) -> Void = { _ in }
    ) {
        #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        guard let submitRefreshForTesting else { return settled(false) }
        #endif
        guard viewModel.canRevalidateBackgroundWork else { return settled(false) }
        let snapshot = viewModel.directProcessingSnapshot()
        if case .held = snapshot.work { return settled(false) }
        if snapshot.work != .unavailable && !viewModel.usesMailboxTransport && snapshot.generation == nil { return settled(false) }
        if viewModel.backgroundRefreshSchedulingAdmissionIsOpen && !viewModel.canSendConnectionTest {
            viewModel.noteBackgroundRefreshSchedulingSkipped()
            return settled(false)
        }
        guard let date = HealthBridgeBackgroundSync.nextEarliestBeginDate(enabled: true, now: now) else { return settled(false) }
        let identifier = HealthBridgeBackgroundSync.appRefreshIdentifier
        arrange(requests, identifier: identifier, viewModel: viewModel, proposed: max(date, snapshot.nextDue ?? date), network: false, settled: settled) { earliest in
            let request = BGAppRefreshTaskRequest(identifier: identifier)
            request.earliestBeginDate = earliest
            #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
            try submitRefreshForTesting(request)
            #else
            try BGTaskScheduler.shared.submit(request)
            #endif
            viewModel.stages(.submission, snapshot.pending)
            viewModel.noteBackgroundRefreshScheduled(earliestBeginDate: earliest)
        } failed: { error in
            viewModel.noteBackgroundRefreshScheduleFailed(error)
        }
    }
}
