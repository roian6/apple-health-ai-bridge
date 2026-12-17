import Foundation

// All timings are local durations. The bounded run UUID and existing temporary
// FIFO references provide correlation without any additional persisted identity.
struct AutomaticSyncOpportunityTiming: Codable, Equatable, Sendable {
    enum AppState: String, Codable { case active, inactive, background, unknown }

    let app: AppState
    let protectedDataAvailable: Bool
    let budgetSeconds: UInt32?
    let queued: Int
    let inFlight: Int
    let oldestRead: AutomaticSyncPendingAgeBucket
    let oldestSealed: AutomaticSyncPendingAgeBucket
    var eligible = 0
    var waitingForCoverage = 0
    var backpressure = 0
    var probeLimit = 0
    var dependency = 0
    var locked = 0

    static func age(_ date: Date?, now: Date, count: Int) -> AutomaticSyncPendingAgeBucket {
        guard count > 0 else { return .none }
        guard let date, date <= now, now.timeIntervalSince(date).isFinite else { return .unknown }
        return .bucket(for: now.timeIntervalSince(date))
    }
}

struct AutomaticSyncStageTiming: Codable, Equatable, Sendable {
    enum Stage: String, Codable {
        case querying, queried, waitingForCoverage, locked, interrupted, sealed, owned, resumed
        case callback, accepted, finalized
    }
    enum Response: String, Codable { case success, clientError, serverError, other, unavailable }

    var stage: Stage
    var queryMS: UInt32?
    var queryToSealMS: UInt32?
    var sealToResumeMS: UInt32?
    var finalizeToResumeMS: UInt32?
    var resumeToNetworkMS: UInt32?
    var networkToResponseMS: UInt32?
    var responseToCallbackMS: UInt32?
    var resumeToCallbackMS: UInt32?
    var callbackToAcceptanceMS: UInt32?
    var callbackToFinalizeMS: UInt32?
    var response: Response?

    static func milliseconds(_ seconds: TimeInterval) -> UInt32? {
        guard seconds.isFinite, seconds >= 0, seconds <= 30 * 86400 else { return nil }
        return UInt32((seconds * 1000).rounded())
    }

    static func elapsed(since start: ContinuousClock.Instant?, until end: ContinuousClock.Instant = .now) -> UInt32? {
        guard let start else { return nil }
        let duration = start.duration(to: end).components
        return milliseconds(Double(duration.seconds) + Double(duration.attoseconds) / 1e18)
    }

    mutating func callback(
        status: Int?, metrics: AutomaticSyncNetworkTiming?, now: Date, resumeToCallbackMS: UInt32? = nil
    ) {
        stage = .callback
        self.resumeToCallbackMS = resumeToCallbackMS
        switch status ?? 0 {
        case 200..<300: response = .success
        case 400..<500: response = .clientError
        case 500..<600: response = .serverError
        case 0: response = .unavailable
        default: response = .other
        }
        resumeToNetworkMS = metrics?.resumeToNetworkMS
        networkToResponseMS = metrics?.networkToResponseMS
        responseToCallbackMS = metrics?.responseEnd.flatMap { Self.milliseconds(now.timeIntervalSince($0)) }
    }
}

// Discard task metrics at the delegate boundary. Only these intervals and
// the transient system response time cross to the local recorder.
struct AutomaticSyncNetworkTiming: Sendable {
    let resumeToNetworkMS: UInt32?
    let networkToResponseMS: UInt32?
    let responseEnd: Date?

    init(resume: Date, network: Date?, responseEnd: Date?) {
        resumeToNetworkMS = network.flatMap { AutomaticSyncStageTiming.milliseconds($0.timeIntervalSince(resume)) }
        networkToResponseMS = network.flatMap { start in
            responseEnd.flatMap { AutomaticSyncStageTiming.milliseconds($0.timeIntervalSince(start)) }
        }
        self.responseEnd = responseEnd
    }
}

public enum AutomaticSyncDiagnosticLane: String, Codable, Equatable, Hashable, Sendable {
    case steps
    case dailyActivity = "daily_activity"
    case workouts
    case sleep
    case quantity
    case mixed
    case noWork = "no_work"

    init(typeCode: String) {
        let canonical = GenericQuantityCoveragePolicy.canonicalTypeCode(for: typeCode)
        switch canonical {
        case HealthBridgeHealthType.steps.typeCode:
            self = .steps
        case HealthBridgeHealthType.workouts.typeCode:
            self = .workouts
        case HealthBridgeHealthType.sleepAnalysis.typeCode:
            self = .sleep
        case let typeCode where HealthBridgeBackgroundSync.dailyActivityTypeCodes.contains(typeCode):
            self = .dailyActivity
        default:
            self = .quantity
        }
    }

    var displayName: String {
        switch self {
        case .dailyActivity:
            return "daily activity"
        case .noWork:
            return "none"
        case .steps, .workouts, .sleep, .quantity, .mixed:
            return rawValue
        }
    }
}

public enum AutomaticSyncDiagnosticWakeSource: String, Codable, Equatable, Sendable {
    case healthKitObserver = "healthkit_observer"
    case observerRetry = "observer_retry"
    case backgroundAppRefresh = "bg_app_refresh"
    case directProcessing = "bg_direct_processing"
    case launchCatchUp = "launch_catch_up"
}

public enum AutomaticSyncDiagnosticTriggerReason: String, Codable, Equatable, Sendable {
    case observerError = "observer_error"
    case observer
    case observerBatch = "observer_batch"
    case scheduledRefresh = "scheduled_refresh"
    case launchCatchUp = "launch_catch_up"
}

public enum AutomaticSyncDiagnosticAdmissionResult: String, Codable, Equatable, Sendable {
    case notReached = "not_reached"
    case prerequisitesUnavailable = "prerequisites_unavailable"
    case durableStateUnavailable = "durable_state_unavailable"
    case accepted
    case skippedAlreadyRunning = "skipped_already_running"
    case skippedDebounced = "skipped_debounced"
}

public enum AutomaticSyncDiagnosticRunOutcome: String, Codable, Equatable, Sendable {
    case accepted
    case deferred
    case skipped
    case interrupted
    case failed
    case completed
}

public enum AutomaticSyncDiagnosticFailureStage: String, Codable, Equatable, Sendable {
    case read
    case store
    case encoding
    case transport
    case unknown

    public init(from decoder: Decoder) throws {
        let rawValue = try decoder.singleValueContainer().decode(String.self)
        self = Self(rawValue: rawValue) ?? .unknown
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

public enum AutomaticSyncDiagnosticFailureCategory: String, Codable, Equatable, Sendable {
    case operationFailed = "operation_failed"
    case cancellation
    case unknown

    public init(from decoder: Decoder) throws {
        let rawValue = try decoder.singleValueContainer().decode(String.self)
        self = Self(rawValue: rawValue) ?? .unknown
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

public struct AutomaticSyncDiagnosticFailure: Codable, Equatable, Sendable {
    public let stage: AutomaticSyncDiagnosticFailureStage
    public let category: AutomaticSyncDiagnosticFailureCategory

    public init(
        stage: AutomaticSyncDiagnosticFailureStage,
        category: AutomaticSyncDiagnosticFailureCategory
    ) {
        self.stage = stage
        self.category = category
    }

    public static let unknown = AutomaticSyncDiagnosticFailure(
        stage: .unknown,
        category: .unknown
    )

    public static func classified(
        stage: AutomaticSyncDiagnosticFailureStage,
        isCancellation: Bool
    ) -> Self {
        if isCancellation {
            return AutomaticSyncDiagnosticFailure(
                stage: stage,
                category: .cancellation
            )
        }
        guard stage != .unknown else { return .unknown }
        return AutomaticSyncDiagnosticFailure(
            stage: stage,
            category: .operationFailed
        )
    }
}

public enum AutomaticSyncPendingAgeBucket: String, Codable, Equatable, Sendable {
    case none
    case unknown
    case underFifteenMinutes = "<15m"
    case fifteenMinutesToOneHour = "15m–1h"
    case oneToSixHours = "1–6h"
    case sixTo24Hours = "6–24h"
    case oneToThreeDays = "1–3d"
    case overThreeDays = ">3d"

    static func bucket(for age: TimeInterval) -> Self {
        switch max(0, age) {
        case ..<900: return .underFifteenMinutes
        case ..<3_600: return .fifteenMinutesToOneHour
        case ..<21_600: return .oneToSixHours
        case ..<86_400: return .sixTo24Hours
        case ..<259_200: return .oneToThreeDays
        default: return .overThreeDays
        }
    }
}

public enum AutomaticSyncObserverCompletionLatencyBucket: String, Codable, Equatable, Sendable {
    case pending
    case notApplicable = "not_applicable"
    case underOneSecond = "<1s"
    case oneToFiveSeconds = "1–5s"
    case fiveToThirtySeconds = "5–30s"
    case thirtyTo120Seconds = "30–120s"
    case over120Seconds = ">120s"

    static func bucket(for latency: TimeInterval) -> Self {
        switch max(0, latency) {
        case ..<1: return .underOneSecond
        case ..<5: return .oneToFiveSeconds
        case ..<30: return .fiveToThirtySeconds
        case ..<120: return .thirtyTo120Seconds
        default: return .over120Seconds
        }
    }
}

public struct AutomaticSyncPendingSnapshot: Equatable, Sendable {
    public let pendingLaneCount: Int
    public let oldestPendingLane: AutomaticSyncDiagnosticLane?
    public let oldestPendingLaneAgeBucket: AutomaticSyncPendingAgeBucket
    public var recovery: BackgroundObserverPendingDiagnostic? = nil

    static let empty = AutomaticSyncPendingSnapshot(
        pendingLaneCount: 0,
        oldestPendingLane: nil,
        oldestPendingLaneAgeBucket: .none
    )
}

@MainActor
public enum AutomaticSyncObserverEventAdmission {
    case continueProcessing
    case complete(AutomaticSyncDiagnosticDraft?)
}

@MainActor
enum AutomaticSyncObserverEventLifecycle {
    static func process(
        startedAt: Date,
        now: () -> Date = Date.init,
        admissionHandler: () async -> AutomaticSyncObserverEventAdmission,
        eventHandler: () async -> AutomaticSyncDiagnosticDraft?,
        acknowledge: () -> Void,
        persistDiagnostic: (AutomaticSyncDiagnosticDraft, TimeInterval) -> Void
    ) async {
        let admission = await admissionHandler()
        let diagnostic: AutomaticSyncDiagnosticDraft?
        let completionLatency: TimeInterval
        switch admission {
        case .continueProcessing:
            completionLatency = now().timeIntervalSince(startedAt)
            acknowledge()
            diagnostic = await eventHandler()
        case .complete(let admittedDiagnostic):
            diagnostic = admittedDiagnostic
            completionLatency = now().timeIntervalSince(startedAt)
            acknowledge()
        }
        guard let diagnostic else { return }
        persistDiagnostic(diagnostic, completionLatency)
    }
}

public struct AutomaticSyncDiagnosticRecord: Codable, Equatable, Sendable {
    public var causalChain: AutomaticSyncCausalChain?
    public let runID: UUID
    public let wakeSource: AutomaticSyncDiagnosticWakeSource
    public let triggerReason: AutomaticSyncDiagnosticTriggerReason
    public let triggerLane: AutomaticSyncDiagnosticLane?
    public let admissionResult: AutomaticSyncDiagnosticAdmissionResult
    public let selectedLane: AutomaticSyncDiagnosticLane
    public let pendingLaneCount: Int
    public let oldestPendingLane: AutomaticSyncDiagnosticLane?
    public let oldestPendingLaneAgeBucket: AutomaticSyncPendingAgeBucket
    public let runOutcome: AutomaticSyncDiagnosticRunOutcome
    public let observerCompletionLatencyBucket: AutomaticSyncObserverCompletionLatencyBucket
    public let failure: AutomaticSyncDiagnosticFailure?
    public let remainingPendingLaneCount: Int

    public init(
        runID: UUID,
        wakeSource: AutomaticSyncDiagnosticWakeSource,
        triggerReason: AutomaticSyncDiagnosticTriggerReason,
        triggerLane: AutomaticSyncDiagnosticLane?,
        admissionResult: AutomaticSyncDiagnosticAdmissionResult,
        selectedLane: AutomaticSyncDiagnosticLane,
        pendingLaneCount: Int,
        oldestPendingLane: AutomaticSyncDiagnosticLane?,
        oldestPendingLaneAgeBucket: AutomaticSyncPendingAgeBucket,
        runOutcome: AutomaticSyncDiagnosticRunOutcome,
        observerCompletionLatencyBucket: AutomaticSyncObserverCompletionLatencyBucket,
        failure: AutomaticSyncDiagnosticFailure? = nil,
        remainingPendingLaneCount: Int,
        causalChain: AutomaticSyncCausalChain? = nil
    ) {
        self.causalChain = causalChain
        self.runID = runID
        self.wakeSource = wakeSource
        self.triggerReason = triggerReason
        self.triggerLane = triggerLane
        self.admissionResult = admissionResult
        self.selectedLane = selectedLane
        self.pendingLaneCount = pendingLaneCount
        self.oldestPendingLane = oldestPendingLane
        self.oldestPendingLaneAgeBucket = oldestPendingLaneAgeBucket
        self.runOutcome = runOutcome
        self.observerCompletionLatencyBucket = observerCompletionLatencyBucket
        self.failure = failure
        self.remainingPendingLaneCount = remainingPendingLaneCount
    }

    public var latestLaneSummary: String {
        let trigger = triggerLane.map { "\(triggerReason.rawValue)/\($0.displayName)" }
            ?? triggerReason.rawValue
        let oldest = oldestPendingLane.map {
            let observedAge = oldestPendingLaneAgeBucket == .unknown
                ? "observed pending age unknown"
                : "observed pending \(oldestPendingLaneAgeBucket.rawValue)"
            return "\($0.displayName) (\(observedAge))"
        } ?? "none"
        let failureSummary = failure.map {
            "; failure=\($0.stage.rawValue)/\($0.category.rawValue)"
        } ?? ""
        return "trigger=\(trigger); admission=\(admissionResult.rawValue); "
            + "selected=\(selectedLane.displayName); pending=\(pendingLaneCount); "
            + "oldest=\(oldest); outcome=\(runOutcome.rawValue); "
            + "remaining=\(remainingPendingLaneCount); observer completion="
            + observerCompletionLatencyBucket.rawValue
            + failureSummary
            + (causalChain.map { chain in
                "; chain=v\(chain.version)" + (chain.truncated ? "/truncated" : "")
                    + (chain.observerFailureRetention.map { "; observer_retention=\($0.rawValue)" } ?? "")
                    + (chain.initialRecoveryPending.map { "; recovery_initial=\($0.durableState.rawValue)/\($0.lanes.count)" } ?? "")
                    + (chain.remainingRecoveryPending.map { "; recovery_remaining=\($0.durableState.rawValue)/\($0.lanes.count)" } ?? "")
                    + "; lanes=" + chain.lanes.map { lane in
                        "\(lane.lane.rawValue)"
                            + (lane.typeCode.map { "[\($0)]" } ?? "")
                            + ":\(lane.attempted ? "attempted" : "selected")"
                            + "/\(lane.query.rawValue)/\(lane.newestSampleAge.rawValue)"
                            + "/\(lane.outbox.rawValue)/\(lane.delivery.rawValue)"
                    }.joined(separator: " -> ")
            } ?? "")
    }

    func replacingRunOutcome(
        _ outcome: AutomaticSyncDiagnosticRunOutcome
    ) -> Self {
        AutomaticSyncDiagnosticRecord(
            runID: runID,
            wakeSource: wakeSource,
            triggerReason: triggerReason,
            triggerLane: triggerLane,
            admissionResult: admissionResult,
            selectedLane: selectedLane,
            pendingLaneCount: pendingLaneCount,
            oldestPendingLane: oldestPendingLane,
            oldestPendingLaneAgeBucket: oldestPendingLaneAgeBucket,
            runOutcome: outcome,
            observerCompletionLatencyBucket: observerCompletionLatencyBucket,
            failure: failure,
            remainingPendingLaneCount: remainingPendingLaneCount,
            causalChain: causalChain
        )
    }

    func replacingObserverCompletionLatency(
        _ bucket: AutomaticSyncObserverCompletionLatencyBucket
    ) -> Self {
        AutomaticSyncDiagnosticRecord(
            runID: runID,
            wakeSource: wakeSource,
            triggerReason: triggerReason,
            triggerLane: triggerLane,
            admissionResult: admissionResult,
            selectedLane: selectedLane,
            pendingLaneCount: pendingLaneCount,
            oldestPendingLane: oldestPendingLane,
            oldestPendingLaneAgeBucket: oldestPendingLaneAgeBucket,
            runOutcome: runOutcome,
            observerCompletionLatencyBucket: bucket,
            failure: failure,
            remainingPendingLaneCount: remainingPendingLaneCount,
            causalChain: causalChain
        )
    }
}
