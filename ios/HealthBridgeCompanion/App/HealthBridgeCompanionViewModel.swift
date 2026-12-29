import Foundation
#if canImport(HealthKit)
import HealthKit
#endif
#if os(iOS)
import UIKit
#endif
import SwiftUI

internal struct RejectedSleepBaselineOutboxItem: Error {
    let itemID: String
    let minimumResetEpoch: UInt64
    let expectedGeneration: String?

    init(
        itemID: String,
        minimumResetEpoch: UInt64,
        expectedGeneration: String? = nil
    ) {
        self.itemID = itemID
        self.minimumResetEpoch = minimumResetEpoch
        self.expectedGeneration = expectedGeneration
    }
}

internal enum CompanionPrivateStorageError: LocalizedError {
    case outboxUnavailable
    case cursorStoreUnavailable
    case sleepManifestUnavailable
    case receiverIdentityUnavailable

    var errorDescription: String? {
        switch self {
        case .outboxUnavailable:
            "The private queued-upload store could not be opened. Uploads remain blocked."
        case .cursorStoreUnavailable:
            "The private synchronization cursor store could not be opened. Uploads remain blocked."
        case .sleepManifestUnavailable:
            "The private Sleep synchronization store could not be opened. Deletion remains pending."
        case .receiverIdentityUnavailable:
            "The saved receiver identity could not be read. Uploads remain blocked."
        }
    }
}

internal struct ReceiverSyncProgressScope: Equatable {
    let receiverBindingID: String
    let connectionGeneration: String
}

enum DisconnectReceiverOutcome: Equatable {
    case disconnected(pendingOutboxCount: Int?)
    case disconnectedWithRecoveryRequired
    case rejected(
        message: String,
        pendingOutboxCount: Int?,
        connectionPreserved: Bool
    )
}

@MainActor
final class HealthBridgeCompanionViewModel: ObservableObject {
    @Published var receiverURLString: String
    @Published var bearerToken: String
    @Published internal var receiverSettingsSaved: Bool
    struct ConnectionCheckNotice {
        let message: String
        let isError: Bool
        internal let generation: String
    }
    @Published internal var lastConnectionCheck: ConnectionCheckNotice?
    var connectionCheckNotice: ConnectionCheckNotice? {
        guard let lastConnectionCheck,
              lastConnectionCheck.generation == settingsStore.receiverSettingsGenerationToken else {
            return nil
        }
        return lastConnectionCheck
    }
    @Published private var publishedStatusIsError = false
    @Published internal var connectionIssue: ConnectionIssue?
    var statusIsError: Bool {
        get { publishedStatusIsError }
        set {
            guard !taskUIPublicationIsSuppressed else { return }
            publishedStatusIsError = newValue
        }
    }
    @Published private var publishedStatusMessage = "Not connected" {
        didSet { appendActivityLog(publishedStatusMessage, isError: publishedStatusIsError) }
    }
    var statusMessage: String {
        get { publishedStatusMessage }
        set {
            guard !taskUIPublicationIsSuppressed else { return }
            pairingInputError = nil
            connectionIssue = nil
            publishedStatusMessage = newValue
        }
    }
    var displayStatusMessage: String {
        if let connectionIssue {
            return connectionIssue.message
        }
        let message = CompanionPrimaryStatusMessage.sanitized(
            from: statusMessage, isError: statusIsError
        )
        return message + (nutritionNotice.isEmpty ? "" : " " + nutritionNotice)
    }
    @Published private var publishedPendingOutboxCount = 0
    @Published internal var inlineUploadActive = false
    @Published internal var backgroundActivity = (inFlight: 0, settling: false)
    var backgroundInFlightCount: Int { backgroundActivity.inFlight }

    @Published private(set) var automaticSyncTimingSummary = ""
    @Published private(set) var automaticSyncLaneDetails = ""
    private var diagnosticsRevision: UInt64 = 0
    private var showingTimings = false

    @discardableResult
    func showActivityDiagnostics(advanced: Bool, timings: Bool) -> Task<Void, Never>? {
        diagnosticsRevision += 1
        let revision = diagnosticsRevision
        if !timings && !automaticSyncDiagnosticStore.timingEnabled {
            automaticSyncDiagnosticStore.invalidateTimings(reset: false)
        }
        showingTimings = advanced && timings
        if !showingTimings, !automaticSyncTimingSummary.isEmpty { automaticSyncTimingSummary = "" }
        guard advanced, timings || automaticSyncLaneDetails.isEmpty else { return nil }
        return Task { [weak self, automaticSyncDiagnosticStore] in
            let presentation = await automaticSyncDiagnosticStore.loadPresentation(timings: timings)
            guard let self, revision == diagnosticsRevision else { return }
            if let lanes = presentation.lanes, backgroundSyncStore.lastRun?.outcome != .accepted {
                publishLanes(lanes)
            }
            if automaticSyncTimingSummary != presentation.timing {
                automaticSyncTimingSummary = presentation.timing
            }
        }
    }

    private func publishLanes(_ summary: String) {
        let parts = summary.components(separatedBy: "; lanes=")
        let details = parts.count > 1 ? parts[1] : ""
        if automaticSyncLaneDetails != details { automaticSyncLaneDetails = details }
        if automaticSyncLaneDiagnosticLine != parts[0] { automaticSyncLaneDiagnosticLine = parts[0] }
    }

    internal func publishDiagnostic(_ record: AutomaticSyncDiagnosticRecord) {
        diagnosticsRevision += 1
        publishLanes(record.latestLaneSummary)
        if showingTimings, record.runOutcome != .accepted { showActivityDiagnostics(advanced: true, timings: true) }
    }

    // Reset and connection changes await tracked tasks with admission closed.
    // Their cleanup must not start another checkpoint behind the revoked writer.
    internal var automaticSyncDiagnosticsRevoked: Bool {
        terminalRecoveryRequestIsActive || taskUIPublicationIsSuppressed
    }

    internal func invalidateActivityDiagnostics() {
        diagnosticsRevision += 1
        automaticSyncDiagnosticStore.invalidateTimings()
        if !automaticSyncTimingSummary.isEmpty { automaticSyncTimingSummary = "" }
        publishLanes("No automatic-sync lane diagnostic recorded.")
    }

    internal var inFlightCount: Int {
        if usesMailboxTransport { return hasPublishedMailboxItem ? 1 : 0 }
        return backgroundInFlightCount + (inlineUploadActive ? 1 : 0)
    }

    internal func refreshBackgroundActivity(pendingItems: [FileOutboxItem]? = nil, reportHold: Bool = false) {
        #if os(iOS)
        let generation = settingsStore.receiverSettingsGenerationToken
        var activity = backgroundUploader.uploadActivity(
            binding: settingsStore.receiverBindingID, generation: generation
        )
        if activity.inFlight == 0, activity.settling || (reportHold && pendingOutboxCount > 0) {
            // A callback can record a permanent rejection before attempting
            // sibling refill. Inspect this queue without consuming a probe.
            if !checkBackgroundQueue(pendingItems, generation: generation, reportHold: reportHold) {
                activity.settling = false
            }
        }
        hasHeldDirectReceipt = manualDirectReceiptHeld || activity.heldReceipt
        backgroundActivity = (activity.inFlight, activity.settling)
        #endif
    }

    private func checkBackgroundQueue(_ pendingItems: [FileOutboxItem]?, generation: String, reportHold: Bool) -> Bool {
        guard let outbox, !usesMailboxTransport, !outbox.requiresLegacyDirectDrain else { return false }
        do {
            let items = try pendingItems ?? outbox.pendingItems()
            guard try outbox.acceptedFinalizationHold() == nil else { return false }
            guard let reason = try outbox.directHold(items, generation: generation) else { return true }
            if reportHold, !inlineUploadActive, connectionIssue == nil, pairingInputError == nil,
               syncPresentation.phase == .directQueued {
                noteDirectHold(reason)
            }
            return false
        } catch {
            return false
        }
    }

    @Published internal var hasPublishedMailboxItem = false
    var pendingOutboxCount: Int {
        get { publishedPendingOutboxCount }
        set {
            guard !taskUIPublicationIsSuppressed else { return }
            publishedPendingOutboxCount = newValue
        }
    }
    var usesMailboxTransport: Bool {
        settingsStore.activeTransport == .mailbox
    }
    var savedReceiverDestination: String {
        if usesMailboxTransport { return "Your Mac" }
        guard let components = URLComponents(string: settingsStore.receiverURLString),
              let host = components.host else { return "Saved receiver" }
        let displayHost = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        return components.port.map { "\(displayHost):\($0)" } ?? displayHost
    }
    @Published internal var hasPendingSleepTransition = false
    @Published internal var acceptedFinalizationHold: AcceptedFinalizationHold?
    @Published private var hasHeldDirectReceipt = false
    var acceptedFinalizationRecoveryMessage: String? {
        if hasHeldDirectReceipt { return FileOutbox.DirectHold.legacyReceipt.correctiveAction }
        guard let hold = acceptedFinalizationHold,
              hold.affectedTypeCodes.contains(HealthBridgeHealthType.sleepAnalysis.typeCode) else { return nil }
        switch hold.reason {
        case .proofMissing:
            return "The server accepted an earlier upload, but this iPhone no longer has enough evidence to finish its local processing safely. Sleep sync is paused to avoid accidentally sending Sleep twice."
        case .cleanupPending:
            return "The server accepted an earlier Sleep upload. This iPhone still needs to finish processing it."
        }
    }
    @Published internal var hasPendingOutboxDeletion = false
    @Published internal var hasPendingPrivateStorageRecovery = false
    @Published internal var hasTransientPrivateStorageFailure = false
    @Published var pairingImportText = ""
    @Published var pairingInputError: ReceiverPairingBundleError?
    @Published internal var setupLinkReplacementFailure: String?
    var pairingInputCorrection: String? {
        guard let pairingInputError else { return nil }
        switch pairingInputError {
        case .invalidJSON, .invalidDeepLink, .missingPayload:
            return "Paste the complete private setup link from your receiver."
        case .invalidReceiverURL:
            return "Enter a complete server address beginning with http:// or https://."
        case .invalidInvitationCode:
            return "Enter all 15 letters and numbers from the invitation code."
        case .unsupportedSchema, .unsupportedTransport:
            return "Create a new setup link with the current receiver."
        case .emptyBearerToken, .emptyInvitationSecret, .crossOriginRedeemURL:
            return "This invitation is incomplete. Create a new link on your receiver."
        }
    }
    @Published var manualPairingServer = ""
    @Published var manualPairingCode = ""
    @Published var isPairing = false
    @Published private var publishedHasPendingPairing: Bool
    internal var pairingStoreUnreadable = false
    internal var hasPendingPairing: Bool {
        get { publishedHasPendingPairing }
        set {
            guard !taskUIPublicationIsSuppressed else { return }
            publishedHasPendingPairing = newValue
        }
    }
    @Published internal var pairingFailurePresentation:
        CompanionPairingFailurePresentationState?
    @Published var backgroundSyncEnabled: Bool
    @Published private var publishedBackgroundSyncStatus: String
    var backgroundSyncStatus: String {
        get { publishedBackgroundSyncStatus }
        set {
            guard !taskUIPublicationIsSuppressed else { return }
            publishedBackgroundSyncStatus = newValue
        }
    }
    @Published var healthPermissionsRequested: Bool

    @Published var healthPermissionNotice = ""
    @Published internal var nutritionNotice = ""
    @Published var healthPermissionNoticeIsError = false
    @Published var isRequestingHealthPermissions = false
    @Published var isCheckingConnection = false
    @Published var isSyncing = false
    @Published private(set) var automaticSyncOwnerIsActive = false
    @Published var healthHistoryDepth: HealthHistoryDepth
    @Published var historicalBackfillState: HealthHistoricalBackfillState
    @Published private(set) var activityLogMessages: [String]
    @Published private(set) var mailboxKeyDiagnosticState: MailboxKeyDiagnosticState
    @Published internal var mailboxDeliveryDiagnosticLines: [MailboxDeliveryDiagnosticLine] = []
    @Published internal var automaticSyncLaneDiagnosticLine: String

    internal var foregroundCatchUpTask: Task<Void, Never>?
    internal var foregroundMailboxOpportunityConsumed = false
    internal var automaticMailboxPolicy = AutomaticMailboxPolicy()
    internal var automaticMailboxPassActive = false
    internal var foregroundMailboxSceneIsActive = false
    @Published internal var bootstrapTask: Task<Void, Never>?
    internal var bootstrapAttemptID: UUID?
    internal var bootstrapWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    internal var bootstrapRetryGeneration: UInt64 = 0
    @Published internal var terminalRecoveryRequestIsActive = false
    internal var pairingTask: Task<Void, Never>?
    internal var pairingAttemptID: UUID?
    internal var pairingOperationKind: PairingOperationCategory?
    internal let pairingRequestEpoch = PairingRequestEpoch()
    internal var backgroundOutboxSchedulingTask: Task<Void, Never>?
    internal var backgroundOutboxSchedulingID: UUID?
    internal var backgroundOutboxSchedulingWaiters: [
        UUID: (schedulingID: UUID, completion: AsyncStream<Void>.Continuation)
    ] = [:]
    internal var trackedSyncTasks: [UUID: Task<Void, Never>] = [:]
    internal var directOutboxTransferRequestCount = 0
    internal var manualDirectPrepass = false
    internal var manualDirectReceiptHeld = false
    // A scene exit ends this pass even if UIKit reports active again before
    // a suspended health check or query returns. Already sealed work can drain.
    internal var manualDirectForeground: Bool?
    internal var canContinueManualDirect: Bool {
        #if os(iOS)
        if let manualDirectForeground {
            let state = directApplicationState()
            return manualDirectForeground && state.active && state.remaining > 0
        }
        #endif
        return true
    }
    #if os(iOS)
    internal var backgroundUploader = BackgroundURLSessionOutboxUploader.shared

    internal var manualUploadWaiter: AsyncStream<Void>.Continuation?

    internal func waitForManualUploadOwners(binding: String, generation: String) async throws {
        let (events, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        manualUploadWaiter = continuation
        defer { manualUploadWaiter = nil; continuation.finish() }
        var iterator = events.makeAsyncIterator()
        while true {
            try Task.checkCancellation()
            guard terminalPayloadActionAdmissionIsOpen, backgroundSyncEnabled,
                  let scope = try settingsStore.directUploadSnapshot(),
                  scope.binding == binding, scope.generation == generation else { throw CancellationError() }
            let activity = backgroundUploader.uploadActivity(binding: binding, generation: generation)
            if activity.inFlight == 0 && !activity.settling { return }
            guard await iterator.next() != nil else { throw CancellationError() }
        }
    }

    func observeBackgroundUploads(_ uploader: BackgroundURLSessionOutboxUploader) {
        backgroundUploader = uploader
        uploader.acceptedWorkChanged = { [weak self, weak uploader] owner in
            // A file ACK can expose a local read even when no upload remains.
            // The scheduler never starts a transfer from this callback.
            guard let self, let uploader, self.backgroundUploader === uploader,
                  self.canRevalidateBackgroundWork,
                  self.settingsStore.receiverBindingID == owner.receiverBindingID,
                  self.automaticSyncConnectionGeneration == owner.receiverGeneration else { return }
            BackgroundRefreshScheduler.scheduleDirectProcessingIfNeeded(
                viewModel: self, expectedGeneration: owner.receiverGeneration
            )
        }
        var busyScope: String?
        uploader.flightChanged = { [weak self, weak uploader] generation in
            guard let self, let uploader, self.backgroundUploader === uploader else { return }
            let queue = try? self.outbox?.pendingQueueSnapshot()
            if let queue { self.pendingOutboxCount = queue.count }
            self.refreshBackgroundActivity(pendingItems: queue?.items, reportHold: true)
            self.manualUploadWaiter?.yield(())
            let scope = self.automaticSyncConnectionGeneration
            let settled = busyScope == scope
            busyScope = self.backgroundActivity.inFlight > 0 || self.backgroundActivity.settling ? scope : nil
            if settled, busyScope == nil, let generation, generation == uploader.refillGeneration,
               uploader.automaticContinuationAdmissionIsOpen,
               self.manualDirectForeground == nil, self.protectedDataAvailable() {
                self.automaticSyncRuntime?.continueAfterUploads()
            }
        }
        refreshBackgroundActivity()
        if backgroundInFlightCount > 0 || backgroundActivity.settling { busyScope = automaticSyncConnectionGeneration }
    }

    enum DirectExecutionContext {
        case activeForeground
        case limited
    }

    var directApplicationState: @MainActor () -> (active: Bool, remaining: TimeInterval) = {
        (UIApplication.shared.applicationState == .active, UIApplication.shared.backgroundTimeRemaining)
    }
    var directExecutionContext: @MainActor (AutomaticSyncEngine.Opportunity, Bool) -> DirectExecutionContext = {
        $0.requiresBackgroundDelivery || !$1 ? .limited : .activeForeground
    }
    internal var automaticDirectOwner: UUID?
    internal var directOpportunity: AutomaticSyncEngine.Opportunity?
    internal var leftForeground = false
    internal var requiresHandoff: Bool {
        guard let directOpportunity else { return false }
        return leftForeground || directExecutionContext(directOpportunity, directApplicationState().active) == .limited
    }
    internal var drainForegroundPack: (@MainActor () throws -> Void)?
    internal var automaticDirectHandoff: (@MainActor () async -> Bool)?
    internal var transitionHandoff: Task<Bool, Never>?
    internal var inlineTransfer: Task<ReceiverUploadResult, Error>?
    #else
    internal var requiresHandoff: Bool { false }
    #endif
    var inlineTimeLimit: TimeInterval = 25
    var directRetryNow: () -> Date = Date.init
    internal var dailyCandidates = Set<String>()
    internal var rawConfirmed: [String: Int] = [:]
    internal var provenNutrition = Set<String>()
    internal var inlineDeadline: ContinuousClock.Instant?
    internal var inlineRemaining: Int?
    internal var retainedOwners = Set<String>()
    internal var directPacker: DirectBatchPacker?
    internal var sealedSequences = 0
    internal var sealedFiles = 0
    internal var activeLaunch = false
    var canStartDirectRead: Bool {
        guard protectedDataAvailable(), canContinueManualDirect else { return false }
        guard let directPacker else { return true }
        // Active launches can drain successive windows as uploads retire.
        // Never truncate a factory sequence to fit a collection budget.
        if activeLaunch { return !requiresHandoff && (try? directHighWater()) == false }
        let limit = requiresHandoff ? AutomaticReadPlan.fileLimit : 4
        #if os(iOS)
        if requiresHandoff {
            guard directApplicationState().remaining > 0.5, (try? directHighWater()) == false else { return false }
        }
        #endif
        return sealedSequences < limit && sealedFiles + directPacker.files.count < limit
    }
    internal var collectingGenerations: [String: Int] = [:]
    internal var automaticDirectPendingTypes: Set<String>?
    internal var automaticDirectReentryTypes: Set<String>?
    internal var automaticDirectDeferredTypes: Set<String> = []
    internal var bootstrapCompleted = false
    internal var backgroundSyncPreferenceGeneration: UInt64 = 0
    internal var automaticSyncPreferenceTask: Task<Void, Never>?
    internal var automaticSyncDisableCleanupTask: Task<Bool, Never>?
    internal var terminalTaskUIPublicationSuppressionDepth = 0
    internal var taskUIPublicationIsSuppressed: Bool {
        terminalTaskUIPublicationSuppressionDepth > 0
    }
    internal var terminalRequestLifecycleSnapshot: TerminalRequestLifecycleSnapshot {
        TerminalRequestLifecycleSnapshot(
            requestIsActive: terminalTransitionRequestIsActive,
            publicationIsSuppressed: taskUIPublicationIsSuppressed,
            payloadAdmissionIsOpen: connectionTerminalBarrier.admissionIsOpen
        )
    }
    internal var terminalUserActionAdmissionIsOpen: Bool {
        !terminalRecoveryRequestIsActive
            && terminalRequestLifecycleSnapshot.admitsUserAction
    }
    internal var terminalPayloadActionAdmissionIsOpen: Bool {
        !terminalRecoveryRequestIsActive
            && terminalRequestLifecycleSnapshot.admitsPayloadAction
    }
    @Published private(set) var backgroundSyncRequestedEnabled: Bool
    internal var outboxIdentityMigrationReady: Bool
    internal var privateStorageAdmissionReady = false
    internal var privateStoragePreparations = 0
    internal var missingObservationOrder: FileOutbox.MissingObservationOrder?
    internal let directOutboxTransferGate = AsyncExclusiveAccessGate()
    #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
    let terminalTransitionRequestGateForTesting = AsyncExclusiveAccessGate()
    private lazy var terminalTransitionRequestCoordinator = TerminalRequestCoordinator(gate: terminalTransitionRequestGateForTesting)
    #else
    private let terminalTransitionRequestCoordinator = TerminalRequestCoordinator()
    #endif
    @Published private(set) var terminalTransitionRequestIsActive = false
    internal let connectionTerminalBarrier = ReceiverConnectionTerminalBarrier()
    internal let encoder = HealthBridgeBatchEncoder()
    internal let receiverClient: ReceiverClient
    internal let settingsStore: ReceiverSettingsStore
    internal let pairingStateStore: ReceiverPairingStateStore
    private let nativeMailboxIO: NativeMailboxPairingIO?
    internal lazy var pairingCoordinator = ReceiverPairingCoordinator(
        client: receiverClient, stateStore: pairingStateStore, settingsStore: settingsStore,
        observationOutbox: { [weak self] in self?.outbox },
        mailboxKeyStore: mailboxKeyStore, nativeMailboxIO: nativeMailboxIO
    )
    internal let mailboxKeyStore: MailboxKeyStore
    internal let backgroundSyncStore: BackgroundSyncSettingsStore
    internal let automaticSyncDiagnosticStore: AutomaticSyncDiagnosticStore
    internal let healthPermissionRequestStore: CompanionHealthPermissionRequestStore
    internal let healthHistoryDepthStore: HealthHistoryDepthSelectionStore
    internal let historicalBackfillStateStore: HealthHistoricalBackfillStateStore
    internal let quantityObservationStore: QuantityObservationStore
    internal let coreLaneUploadProofStore: CoreLaneUploadProofStore
    internal let acceptedTransferStore: LastAcceptedTransferObservationStore
    internal var outbox: FileOutbox?
    internal let outboxDirectoryURL: URL?
    internal var cursorStore: FileSyncCursorStore?
    internal let cursorStoreFileURL: URL?
    internal var cursorStateNeedsRecovery = false
    internal var connectionStateNeedsRecovery = false
    internal var sleepManifestStore: SleepSyncManifestStoring?
    internal let sleepManifestFileURL: URL?
    internal let sleepResetEpochStore: SleepResetEpochStore
    internal let sleepSyncPreparer: AnchoredSleepSyncPreparer
    var observeSleepOutboxPayloadReadForTesting: @Sendable () -> Void = {}
    #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
    var observeSleepEnqueueAttemptForTesting: @MainActor () -> Void = {}
    #endif
    internal let readAnchoredSleepChanges: (@MainActor (
        String?, Date?, Date
    ) async throws -> HealthKitAnchoredSleepChanges)?
    internal let readAnchoredStepChanges: (@MainActor (
        String?, Date?, Date
    ) async throws -> HealthKitAnchoredStepChanges)?
    internal let readAnchoredWorkoutChanges: (@MainActor (
        String?, Date?, Date
    ) async throws -> HealthKitAnchoredWorkoutChanges)?
    internal let readWorkoutHistory: (@MainActor (Date, Date) async throws -> [HealthKitWorkoutSummary])?
    internal let automaticSyncEligibleTypeCodesForTesting: [String]?
    internal let readDailyActivityAggregates: (@MainActor (
        [String], Date, Date, Calendar
    ) async throws -> [HealthKitDailyActivityAggregate])?
    internal let readAnchoredQuantityChanges: (@MainActor (
        String, String?, Date?, Date
    ) async throws -> HealthKitAnchoredQuantityChanges)?
    internal let requestProjectionReadAuthorization: (@MainActor ([String]) async throws -> Void)?
    internal let scheduleDirectBackgroundUploads: (@MainActor () async throws -> DirectUploadPublication)?
    internal let retainedBackgroundUploadOwnership: (@MainActor (
        String, String, String
    ) async -> Bool)?
    internal let cancelInheritedLegacyUploads: @MainActor () async -> BackgroundUploadCancellationResult
    internal let terminalBackgroundPayloadDrain: (@MainActor () async -> Bool)?
    internal let platformBackgroundPayloadDrain: (@MainActor () async -> Bool)?
    internal let productionMailboxDelivery: (@MainActor () throws -> ProductionMailboxDelivery)?
    internal let terminalRecoveryDrainTimeoutNanoseconds: UInt64
    internal var sleepSourceKey: String?
    internal lazy var manualSyncProcessor = ManualSyncProcessor(viewModel: self)
    internal weak var automaticSyncRuntime: AutomaticSyncRuntime?
    internal var backgroundAutomaticSyncFailure: AutomaticSyncDiagnosticFailure?
    var protectedDataAvailable: () -> Bool = {
        #if os(iOS)
        UIApplication.shared.isProtectedDataAvailable
        #else
        true
        #endif
    }

    // Scoped to the current collection only. No subsequent grant consults it.
    internal enum AutomaticReadPhase { case idle, inaccessible }
    internal var automaticReadPhase = AutomaticReadPhase.idle
    internal var readInterruptedByProtection: Bool { automaticReadPhase == .inaccessible }

    internal var protectedDataUnlockedAt: Date?

    func noteProtectedDataUnlock() {
        protectedDataUnlockedAt = Date()
    }

    func stage(_ event: AutomaticSyncDiagnosticStore.Stage, _ lane: String, at time: Date? = nil) {
        guard !automaticSyncDiagnosticsRevoked else { return }
        automaticSyncDiagnosticStore.measure(event, types: [lane], now: time ?? directRetryNow())
    }

    func stages(_ event: AutomaticSyncDiagnosticStore.Stage, _ lanes: Set<String>) {
        guard automaticSyncDiagnosticStore.timingEnabled else { return }
        let now = directRetryNow()
        let dates = event == .pending ? (try? backgroundSyncStore.pendingReadDates()) : nil
        let ages = dates?.mapValues { AutomaticSyncPendingAgeBucket.bucket(for: now.timeIntervalSince($0)) }
        automaticSyncDiagnosticStore.measure(event, types: lanes, now: now, ages: ages ?? [:])
    }

    func noteAutomaticSyncExpiration() {
        automaticSyncDiagnosticStore.noteEvent(.expiration)
    }

    internal var backgroundAutomaticSyncQuerySucceeded = false
    internal var lastOutboxNotice = ""
    #if canImport(HealthKit)
    internal var automaticSyncActiveObserverCount = 0
    internal var backgroundDeliveryRegistrationExpectedCount = 0
    internal var backgroundDeliveryRegistrationResults: [String: Bool] = [:]
    #endif

    init(
        receiverClient: ReceiverClient = ReceiverClient(),
        settingsStore: ReceiverSettingsStore = ReceiverSettingsStore(),
        pairingStateStore: ReceiverPairingStateStore? = nil,
        backgroundSyncStore: BackgroundSyncSettingsStore = BackgroundSyncSettingsStore(),
        automaticSyncDiagnosticStore: AutomaticSyncDiagnosticStore = AutomaticSyncDiagnosticStore(),
        healthPermissionRequestStore: CompanionHealthPermissionRequestStore = CompanionHealthPermissionRequestStore(),
        healthHistoryDepthStore: HealthHistoryDepthSelectionStore = HealthHistoryDepthSelectionStore(),
        historicalBackfillStateStore: HealthHistoricalBackfillStateStore = HealthHistoricalBackfillStateStore(),
        quantityObservationStore: QuantityObservationStore = QuantityObservationStore(),
        coreLaneUploadProofStore: CoreLaneUploadProofStore = CoreLaneUploadProofStore(),
        acceptedTransferStore: LastAcceptedTransferObservationStore = LastAcceptedTransferObservationStore(),
        outbox: FileOutbox? = HealthBridgeCompanionViewModel.makeDefaultOutbox(),
        outboxDirectoryURL: URL? = HealthBridgeCompanionViewModel.defaultOutboxDirectoryURL(),
        cursorStore: FileSyncCursorStore? = HealthBridgeCompanionViewModel.makeDefaultCursorStore(),
        cursorStoreFileURL: URL? = HealthBridgeCompanionViewModel.defaultCursorStoreFileURL(),
        sleepManifestStore: SleepSyncManifestStoring? = HealthBridgeCompanionViewModel.makeDefaultSleepManifestStore(),
        sleepManifestFileURL: URL? = HealthBridgeCompanionViewModel.defaultSleepManifestFileURL(),
        sleepResetEpochStore: SleepResetEpochStore = SleepResetEpochStore(),
        sleepSyncPreparer: AnchoredSleepSyncPreparer = AnchoredSleepSyncPreparer(),
        mailboxKeyStore: MailboxKeyStore = MailboxKeyStore(
            service: HealthBridgeAppIdentity.mailboxKeychainServiceName
        ),
        nativeMailboxIO: NativeMailboxPairingIO? = nil,
        readAnchoredSleepChanges: (@MainActor (
            String?, Date?, Date
        ) async throws -> HealthKitAnchoredSleepChanges)? = nil,
        readAnchoredStepChanges: (@MainActor (
            String?, Date?, Date
        ) async throws -> HealthKitAnchoredStepChanges)? = nil,
        readAnchoredWorkoutChanges: (@MainActor (
            String?, Date?, Date
        ) async throws -> HealthKitAnchoredWorkoutChanges)? = nil,
        readWorkoutHistory: (@MainActor (Date, Date) async throws -> [HealthKitWorkoutSummary])? = nil,
        automaticSyncEligibleTypeCodesForTesting: [String]? = nil,
        readDailyActivityAggregates: (@MainActor (
            [String], Date, Date, Calendar
        ) async throws -> [HealthKitDailyActivityAggregate])? = nil,
        scheduleDirectBackgroundUploads: (@MainActor () async throws -> DirectUploadPublication)? = nil,
        retainedBackgroundUploadOwnership: (@MainActor (
            String, String, String
        ) async -> Bool)? = nil,
        cancelInheritedLegacyUploads: @escaping @MainActor () async -> BackgroundUploadCancellationResult = {
            await BackgroundURLSessionOutboxUploader.shared.cancelInheritedLegacyUploads()
        },
        terminalBackgroundPayloadDrain: (@MainActor () async -> Bool)? = nil,
        terminalRecoveryDrainTimeoutNanoseconds: UInt64 = 5_000_000_000,
        platformBackgroundPayloadDrain: (@MainActor () async -> Bool)? = nil,
        productionMailboxDelivery: (@MainActor () throws -> ProductionMailboxDelivery)? = nil,
        readAnchoredQuantityChanges: (@MainActor (
            String, String?, Date?, Date
        ) async throws -> HealthKitAnchoredQuantityChanges)? = nil,
        requestProjectionReadAuthorization: (@MainActor ([String]) async throws -> Void)? = nil
    ) {
        let pairingStateStore = pairingStateStore ?? ReceiverPairingStateStore(
            enrollmentStore: KeychainReceiverTokenStore(account: "pairing-observation-enrollment"),
            canCreateInstallation: settingsStore.receiverSettingsAreCleared
        )
        let pendingPairingMayExist: Bool
        do {
            pendingPairingMayExist = try pairingStateStore.loadPending() != nil
        } catch {
            pendingPairingMayExist = true
            pairingStoreUnreadable = true
        }
        self.receiverClient = receiverClient
        self.settingsStore = settingsStore
        self.pairingStateStore = pairingStateStore
        self.mailboxKeyStore = mailboxKeyStore
        self.nativeMailboxIO = nativeMailboxIO
        self.backgroundSyncStore = backgroundSyncStore
        self.automaticSyncDiagnosticStore = automaticSyncDiagnosticStore
        self.healthPermissionRequestStore = healthPermissionRequestStore
        #if canImport(HealthKit)
        let currentRuntimePermissionTypeCodes = HealthKitReadTypeCatalog.availableTypeCodes(
            forTypeCodes: HealthBridgeBackgroundSync.supportedUnifiedReadTypeCodes
        )
        healthPermissionRequestStore.invalidateIfRuntimeCoverageChanged(
            currentRuntimeTypeCodes: currentRuntimePermissionTypeCodes
        )
        #endif
        self.healthHistoryDepthStore = healthHistoryDepthStore
        self.historicalBackfillStateStore = historicalBackfillStateStore
        self.quantityObservationStore = quantityObservationStore
        self.coreLaneUploadProofStore = coreLaneUploadProofStore
        self.acceptedTransferStore = acceptedTransferStore
        self.outbox = outbox
        #if !HEALTH_BRIDGE_MAILBOX_QA
        outbox?.automaticSyncDiagnosticStore = automaticSyncDiagnosticStore
        outbox?.recoverySettingsStore = settingsStore
        #endif
        self.outboxDirectoryURL = outbox?.directoryURL ?? outboxDirectoryURL
        let resolvedCursorStoreFileURL = cursorStore?.fileURL ?? cursorStoreFileURL
        var resolvedCursorStore = cursorStore
        var initialCursorStateNeedsRecovery = false
        var initialCursorTransientFailure = false
        do {
            if resolvedCursorStore == nil, let resolvedCursorStoreFileURL {
                resolvedCursorStore = try FileSyncCursorStore(fileURL: resolvedCursorStoreFileURL)
            }
            guard let resolvedCursorStore else {
                throw CompanionPrivateStorageError.cursorStoreUnavailable
            }
            try resolvedCursorStore.validateReadableAndWritable()
        } catch FileSyncCursorStoreError.invalidData {
            resolvedCursorStore = nil
            initialCursorStateNeedsRecovery = true
        } catch {
            resolvedCursorStore = nil
            initialCursorTransientFailure = true
        }
        self.cursorStore = resolvedCursorStore
        self.cursorStoreFileURL = resolvedCursorStoreFileURL
        self.sleepManifestStore = sleepManifestStore
        self.sleepManifestFileURL = sleepManifestFileURL
        self.sleepResetEpochStore = sleepResetEpochStore
        self.sleepSyncPreparer = sleepSyncPreparer
        self.readAnchoredSleepChanges = readAnchoredSleepChanges
        self.readAnchoredStepChanges = readAnchoredStepChanges
        self.readAnchoredWorkoutChanges = readAnchoredWorkoutChanges
        self.readWorkoutHistory = readWorkoutHistory
        self.automaticSyncEligibleTypeCodesForTesting = automaticSyncEligibleTypeCodesForTesting
        self.readDailyActivityAggregates = readDailyActivityAggregates
        self.readAnchoredQuantityChanges = readAnchoredQuantityChanges
        self.requestProjectionReadAuthorization = requestProjectionReadAuthorization
        self.scheduleDirectBackgroundUploads = scheduleDirectBackgroundUploads
        self.retainedBackgroundUploadOwnership = retainedBackgroundUploadOwnership
        self.cancelInheritedLegacyUploads = cancelInheritedLegacyUploads
        self.terminalBackgroundPayloadDrain = terminalBackgroundPayloadDrain
        self.platformBackgroundPayloadDrain = platformBackgroundPayloadDrain
        self.productionMailboxDelivery = productionMailboxDelivery
        self.terminalRecoveryDrainTimeoutNanoseconds = terminalRecoveryDrainTimeoutNanoseconds
        self.sleepSourceKey = (try? pairingStateStore.loadOrCreateInstallationID()).map {
            "apple_health.phone.\($0.lowercased())"
        }
        let atomicConnectionRecordReady: Bool
        let initialConnectionStateNeedsRecovery: Bool
        let initialConnectionTransientFailure: Bool
        do {
            try settingsStore.ensureAtomicConnectionRecord()
            atomicConnectionRecordReady = true
            initialConnectionStateNeedsRecovery = false
            initialConnectionTransientFailure = false
        } catch {
            atomicConnectionRecordReady = false
            initialConnectionStateNeedsRecovery = ReceiverConnectionRecordRecoveryPolicy
                .requiresDestructiveRecovery(error)
            initialConnectionTransientFailure = !initialConnectionStateNeedsRecovery
        }
        let savedBearerToken: String
        let bearerTokenReadSucceeded: Bool
        do {
            savedBearerToken = try settingsStore.loadBearerToken()
            bearerTokenReadSucceeded = true
        } catch {
            savedBearerToken = ""
            bearerTokenReadSucceeded = false
        }
        let savedMailboxBindingID: String?
        if atomicConnectionRecordReady, bearerTokenReadSucceeded {
            savedMailboxBindingID = try? Self.validatedMailboxBindingID(
                settingsStore: settingsStore,
                mailboxKeyStore: mailboxKeyStore,
                bearerToken: savedBearerToken
            )
        } else {
            savedMailboxBindingID = nil
        }
        let outboxIdentityMigrationSucceeded: Bool
        if let outbox,
           !outbox.destructiveRecoveryIsRequested,
           atomicConnectionRecordReady,
           bearerTokenReadSucceeded {
            do {
                let currentBindingID = settingsStore.receiverBindingID
                if let currentBindingID,
                   Self.receiverSettingsAreComplete(
                       urlString: settingsStore.receiverURLString,
                       bearerToken: savedBearerToken
                   ) {
                    _ = try outbox.migrateLegacyHashedReceiverIdentities(
                        currentReceiverURLString: settingsStore.receiverURLString,
                        currentBearerToken: savedBearerToken,
                        currentBindingID: currentBindingID
                    )
                }
                outboxIdentityMigrationSucceeded = ReceiverOutboxAdmissionPolicy.isReady(
                    pendingReceiverIdentities: try outbox.pendingItems().map(\.receiverIdentity),
                    currentBindingID: currentBindingID,
                    hasBearerToken: !savedBearerToken.isEmpty,
                    committedMailboxBindingID: savedMailboxBindingID
                )
            } catch {
                outboxIdentityMigrationSucceeded = false
            }
        } else {
            outboxIdentityMigrationSucceeded = false
        }
        self.receiverURLString = settingsStore.receiverURLString
        self.bearerToken = savedBearerToken
        let savedReceiverSettingsAreComplete = (Self.receiverSettingsAreComplete(
            urlString: settingsStore.receiverURLString,
            bearerToken: savedBearerToken
        ) || savedMailboxBindingID != nil)
            && settingsStore.receiverBindingID != nil && outboxIdentityMigrationSucceeded
        self.receiverSettingsSaved = savedReceiverSettingsAreComplete
        self.outboxIdentityMigrationReady = outboxIdentityMigrationSucceeded
        self.backgroundSyncEnabled = backgroundSyncStore.isEnabled
        self.backgroundSyncRequestedEnabled = backgroundSyncStore.isEnabled
        self.publishedHasPendingPairing = pendingPairingMayExist
        self.cursorStateNeedsRecovery = initialCursorStateNeedsRecovery
        self.connectionStateNeedsRecovery = initialConnectionStateNeedsRecovery
        self.hasPendingPrivateStorageRecovery = initialCursorStateNeedsRecovery || initialConnectionStateNeedsRecovery
        self.hasTransientPrivateStorageFailure = initialCursorTransientFailure || initialConnectionTransientFailure
        self.publishedBackgroundSyncStatus = HealthBridgeCompanionViewModel.describeBackgroundSync(backgroundSyncStore)
        self.healthPermissionsRequested = healthPermissionRequestStore.wasRequested
        self.healthHistoryDepth = healthHistoryDepthStore.historyDepth
        self.historicalBackfillState = historicalBackfillStateStore.state
        self.activityLogMessages = []
        self.mailboxKeyDiagnosticState = mailboxKeyStore.diagnosticState()
        if backgroundSyncStore.lastRun?.outcome == .accepted {
            self.automaticSyncLaneDiagnosticLine =
                "Previous automatic-sync run was interrupted after acceptance; final diagnostic unavailable."
        } else {
            self.automaticSyncLaneDiagnosticLine = "No automatic-sync lane diagnostic recorded."
        }
        self.publishedPendingOutboxCount = (try? outbox?.pendingQueueSnapshot().count) ?? 0
        self.acceptedFinalizationHold = try? outbox?.acceptedFinalizationHold()
        self.hasPendingSleepTransition = Self.sleepStorageMayNeedRecovery(in: sleepManifestStore)
        self.hasPendingOutboxDeletion = outbox?.destructiveRecoveryIsRequested ?? true
        if outbox == nil {
            self.statusIsError = true
            self.statusMessage = "The private queued-upload store could not be opened. Automatic and manual uploads remain blocked."
        } else if initialConnectionStateNeedsRecovery {
            self.statusIsError = true
            self.statusMessage = "A saved connection from an older or damaged app state must be reset and paired again before any upload."
        } else if outbox?.requiresLegacyDirectDrain == true {
            noteDirectHold(.legacyLedger)
        } else if !outboxIdentityMigrationSucceeded {
            self.statusIsError = true
            self.statusMessage = "Queued-upload privacy migration failed. Automatic and manual uploads remain unavailable until the local outbox is cleared or migration succeeds."
        } else if !bearerToken.isEmpty {
            self.statusMessage = "Loaded saved connection from this iPhone."
        }
        appendActivityLog(statusMessage, isError: statusIsError)
        #if os(iOS)
        observeBackgroundUploads(.shared)
        #endif
    }

    // Evidence is a scheduling hint only. The finalizer must still prove the
    // exact item, binding, generation and committed manifest before cleanup.
    internal enum LegacySleepEvidence { case unreadable, mismatch, candidate(String) }
    internal var legacySleepEvidence: (
        revision: SleepSyncStorageRevision, binding: String?, generation: String, evidence: LegacySleepEvidence
    )?

    internal func performDisconnectReceiverWhileHoldingRequestGate(enteredTransition: inout Bool) async -> DisconnectReceiverOutcome {
        do {
            #if os(iOS)
            if let outbox, try settingsStore.directUploadSnapshot() != nil {
                let resumeDiagnostics = automaticSyncDiagnosticStore.suspendRecording()
                defer { resumeDiagnostics() }
                automaticSyncDiagnosticStore.invalidateTimings()
                try await backgroundUploader.settleReceiptsBeforeDisconnect(in: outbox)
            }
            #endif
            try requireTrustedEmptyOutboxForConnectionTransition(
                outboxIdentityAdmissionWasReady: outboxIdentityMigrationReady
            )
            enteredTransition = true
            pairingRequestEpoch.invalidate()
            let transition = try await performTerminalConnectionTransitionWhileHoldingRequestGate(
                cancelPairingOperation: true,
                purpose: .disconnect
            ) { expectedGeneration in
                let expectedBindingID = self.settingsStore.receiverBindingID
                let backgroundSyncWasEnabled = self.backgroundSyncRequestedEnabled
                let expectedBackgroundSyncPreferenceGeneration =
                    self.backgroundSyncPreferenceGeneration
                let cancellationOutcome: ReceiverPairingCancellationOutcome
                do {
                    try self.backgroundSyncStore.setEnabledDurably(false)
                    cancellationOutcome = try self.pairingCoordinator.cancelPendingPairing(
                        expectedGeneration: expectedGeneration
                    )
                } catch {
                    let cancellationRecoveryIsPending =
                        (try? self.pairingCoordinator.hasPendingCancellationRecovery()) ?? true
                    let connectionIsUnchanged =
                        self.settingsStore.receiverSettingsGenerationToken == expectedGeneration
                        && self.settingsStore.receiverBindingID == expectedBindingID
                    let backgroundSyncPreferenceIsUnchanged =
                        self.backgroundSyncPreferenceGeneration
                        == expectedBackgroundSyncPreferenceGeneration
                    if self.committedReceiverSettingsAreComplete,
                       connectionIsUnchanged,
                       backgroundSyncPreferenceIsUnchanged,
                       !cancellationRecoveryIsPending {
                        do {
                            try self.backgroundSyncStore.setEnabledDurably(
                                backgroundSyncWasEnabled
                            )
                        } catch {
                            self.backgroundSyncRequestedEnabled = false
                            self.backgroundSyncEnabled = false
                        }
                    } else {
                        self.backgroundSyncRequestedEnabled = false
                        self.backgroundSyncEnabled = false
                    }
                    throw error
                }
                self.backgroundSyncPreferenceGeneration &+= 1
                self.backgroundSyncRequestedEnabled = false
                self.backgroundSyncEnabled = false
                self.automaticSyncRuntime?.stopAdmission()
                return cancellationOutcome == .committedCleanupPending
            }
            let trustedPendingOutboxCount = self.trustedPendingOutboxCount()
            let cancellationCleanupRecoveryRequired = transition.result
            if cancellationCleanupRecoveryRequired {
                privateStorageAdmissionReady = false
                outboxIdentityMigrationReady = false
                hasPendingPrivateStorageRecovery = true
                automaticSyncRuntime?.stopAdmission()
            }
            receiverURLString = settingsStore.receiverURLString
            bearerToken = ""
            receiverSettingsSaved = false
            hasPendingPairing = ((try? pairingCoordinator.hasPendingPairing()) ?? false)
                || cancellationCleanupRecoveryRequired
            mailboxDeliveryDiagnosticLines = []
            setupLinkReplacementFailure = nil
            backgroundSyncStatus = "Automatic sync is off. Sync Now still works."
            refreshPendingOutboxCount()
            if cancellationCleanupRecoveryRequired || transition.postCommitRecoveryRequired {
                statusIsError = true
                statusMessage = "Disconnected and turned automatic sync off. Private sync storage must recover before uploads can resume."
                return .disconnectedWithRecoveryRequired
            }
            statusIsError = false
            if let trustedPendingOutboxCount {
                statusMessage = "Disconnected and turned automatic sync off. Queued uploads: \(trustedPendingOutboxCount)."
            } else {
                statusMessage = "Disconnected and turned automatic sync off. Queued-upload status is unavailable."
            }
            return .disconnected(pendingOutboxCount: trustedPendingOutboxCount)
        } catch {
            reloadCommittedReceiverSettings()
            hasPendingPairing = (try? pairingCoordinator.hasPendingPairing()) ?? true
            let trustedPendingOutboxCount = self.trustedPendingOutboxCount()
            refreshPendingOutboxCount()
            let connectionPreserved = receiverSettingsSaved
            let failureMessage = "Disconnect failed: \(describe(error))"
            statusIsError = true
            statusMessage = failureMessage
            let notice = if error as? ReceiverConnectionTerminalBarrierError
                == .backgroundPayloadCancellationNotFinalized {
                "Background uploads haven’t finished stopping. Wait for cleanup, then try disconnecting again."
            } else if connectionPreserved,
                      let message = acceptedFinalizationRecoveryMessage {
                "\(message) Review Recovery in Settings before disconnecting."
            } else if connectionPreserved,
                      error as? ReceiverOutboxIdentityError == .receiverTransitionRequiresEmptyOutbox,
                      outboxIdentityMigrationReady, outbox?.destructiveRecoveryIsRequested == false,
                      let trustedPendingOutboxCount, trustedPendingOutboxCount > 0 {
                "Queued uploads are waiting on this iPhone. Bring the server back and tap Sync Now to send them, or use Reset Private Sync State in Settings to discard them and rebuild local sync history before disconnecting."
            } else if connectionPreserved {
                "Your saved server connection was not removed. Review Recovery in Settings, then try disconnecting again."
            } else {
                "Health Bridge couldn’t finish disconnecting. Review the saved connection and Recovery in Settings."
            }
            return .rejected(
                message: notice,
                pendingOutboxCount: trustedPendingOutboxCount,
                connectionPreserved: connectionPreserved
            )
        }
    }

    internal func refreshMailboxKeyDiagnosticState() {
        mailboxKeyDiagnosticState = mailboxKeyStore.diagnosticState()
    }

    internal func withTerminalTransitionRequestGate<Result>(
        allowDuringActiveBootstrap: Bool = false,
        afterSuccessfulRelease: (@MainActor () -> Void)? = nil,
        _ operation: @escaping @MainActor () async throws -> Result
    ) async throws -> Result {
        guard !terminalTransitionRequestIsActive else {
            throw CancellationError()
        }
        terminalTransitionRequestIsActive = true
        do {
            let result = try await terminalTransitionRequestCoordinator.perform(
                canStartAfterAcquire: { [self] in
                    allowDuringActiveBootstrap || bootstrapTask == nil
                },
                operation: operation
            )
            terminalTransitionRequestIsActive = false
            afterSuccessfulRelease?()
            return result
        } catch {
            terminalTransitionRequestIsActive = false
            throw error
        }
    }

    func requestBackgroundSyncEnabled(_ enabled: Bool) {
        if enabled, !terminalUserActionAdmissionIsOpen {
            backgroundSyncRequestedEnabled = backgroundSyncEnabled
            statusIsError = true
            statusMessage = "Automatic sync was not enabled because a connection or recovery action is still finishing. Try again after it completes."
            return
        }
        backgroundSyncPreferenceGeneration &+= 1
        let preferenceGeneration = backgroundSyncPreferenceGeneration
        backgroundSyncRequestedEnabled = enabled

        if !enabled {
            beginAutomaticSyncDisable(preferenceGeneration: preferenceGeneration)
            return
        }
        let expectedReceiverGeneration = settingsStore.receiverSettingsGenerationToken
        let expectedReceiverBindingID = settingsStore.receiverBindingID
        scheduleAutomaticSyncEnable(
            preferenceGeneration: preferenceGeneration,
            expectedReceiverGeneration: expectedReceiverGeneration,
            expectedReceiverBindingID: expectedReceiverBindingID
        )
    }

    private func receiverIdentityMatches(
        expectedGeneration: String,
        expectedBindingID: String?
    ) -> Bool {
        guard let expectedBindingID else { return false }
        return settingsStore.receiverSettingsGenerationToken == expectedGeneration
            && settingsStore.receiverBindingID == expectedBindingID
    }

    private func beginAutomaticSyncDisable(preferenceGeneration: UInt64) {
        backgroundSyncEnabled = false
        backgroundSyncStatus = "Automatic sync is turning off…"
        statusIsError = false
        statusMessage = "Automatic sync is turning off."
        automaticSyncRuntime?.stopAdmission()

        let disableWasDurablyPersisted: Bool
        do {
            try backgroundSyncStore.setEnabledDurably(false)
            disableWasDurablyPersisted = true
        } catch {
            disableWasDurablyPersisted = false
        }

        let previousCleanupTask = automaticSyncDisableCleanupTask
        let cleanupTask = Task { @MainActor [weak self] in
            _ = await previousCleanupTask?.value
            guard let self else { return false }
            await self.automaticSyncRuntime?.cancelAndWait()
            await self.cancelAndAwaitForegroundPayloadTasks()
            let cleanupWasFullyFinalized = await self.drainBackgroundPayloadCancellation()

            guard self.backgroundSyncPreferenceGeneration == preferenceGeneration,
                  !self.backgroundSyncRequestedEnabled else {
                return cleanupWasFullyFinalized
            }
            if !disableWasDurablyPersisted {
                self.statusIsError = true
                self.statusMessage = "Automatic sync is off for this app session, but its durable disable intent could not be saved."
                self.backgroundSyncStatus = "Automatic sync is off, but saving the disable intent failed."
                return cleanupWasFullyFinalized
            }
            if !cleanupWasFullyFinalized {
                self.statusIsError = true
                self.statusMessage = "Automatic sync is off. Background transfer cleanup is still pending."
                self.backgroundSyncStatus = "Automatic sync is off; background transfer cleanup remains fail-closed."
                return false
            }
            self.statusIsError = false
            self.statusMessage = "Automatic sync is off. Sync Now still works."
            self.backgroundSyncStatus = "Automatic sync is off. Sync Now still works."
            return true
        }
        automaticSyncDisableCleanupTask = cleanupTask
    }

    private func scheduleAutomaticSyncEnable(
        preferenceGeneration: UInt64,
        expectedReceiverGeneration: String,
        expectedReceiverBindingID: String?
    ) {
        let pendingCleanupTask = automaticSyncDisableCleanupTask
        let enableTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let cleanupWasFullyFinalized: Bool
            if let pendingCleanupTask {
                if await pendingCleanupTask.value {
                    cleanupWasFullyFinalized = true
                } else {
                    await self.cancelAndAwaitForegroundPayloadTasks()
                    cleanupWasFullyFinalized = await self.drainBackgroundPayloadCancellation()
                }
            } else {
                await self.cancelAndAwaitForegroundPayloadTasks()
                cleanupWasFullyFinalized = await self.drainBackgroundPayloadCancellation()
            }
            guard cleanupWasFullyFinalized else {
                guard self.backgroundSyncPreferenceGeneration == preferenceGeneration,
                      self.backgroundSyncRequestedEnabled else {
                    return
                }
                self.automaticSyncRuntime?.stopAdmission()
                self.backgroundSyncEnabled = false
                self.backgroundSyncRequestedEnabled = false
                self.statusIsError = true
                self.statusMessage = "Automatic sync stayed off because background transfer cleanup did not fully finish."
                self.backgroundSyncStatus = "Automatic sync is off; retry after background transfer cleanup finishes."
                return
            }

            if let bootstrapTask = self.bootstrapTask {
                await bootstrapTask.value
            }
            while self.terminalTransitionRequestIsActive {
                guard self.backgroundSyncPreferenceGeneration == preferenceGeneration,
                      self.backgroundSyncRequestedEnabled else {
                    return
                }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            guard self.backgroundSyncPreferenceGeneration == preferenceGeneration,
                  self.backgroundSyncRequestedEnabled else {
                return
            }
            do {
                try await self.withTerminalTransitionRequestGate(
                    allowDuringActiveBootstrap: true,
                    afterSuccessfulRelease: { [weak self] in
                        guard let self,
                              self.backgroundSyncPreferenceGeneration == preferenceGeneration,
                              self.backgroundSyncRequestedEnabled,
                              self.backgroundSyncEnabled,
                              self.receiverIdentityMatches(
                                  expectedGeneration: expectedReceiverGeneration,
                                  expectedBindingID: expectedReceiverBindingID
                              ) else {
                            return
                        }
                        self.activateAutomaticSyncIfReady()
                    }
                ) { [self] in
                    guard backgroundSyncPreferenceGeneration == preferenceGeneration,
                          backgroundSyncRequestedEnabled else {
                        return
                    }
                    guard receiverIdentityMatches(
                        expectedGeneration: expectedReceiverGeneration,
                        expectedBindingID: expectedReceiverBindingID
                    ) else {
                        automaticSyncRuntime?.stopAdmission()
                        backgroundSyncEnabled = false
                        backgroundSyncRequestedEnabled = false
                        statusIsError = true
                        statusMessage = "Automatic sync stayed off because the connected receiver changed while the request was pending."
                        backgroundSyncStatus = "Automatic sync is off; turn it on again for the current receiver."
                        return
                    }
                    guard !taskUIPublicationIsSuppressed,
                          connectionTerminalBarrier.admissionIsOpen,
                          automaticSyncEnablePrerequisitesReady else {
                        automaticSyncRuntime?.stopAdmission()
                        backgroundSyncEnabled = false
                        backgroundSyncRequestedEnabled = false
                        statusIsError = true
                        statusMessage = "Automatic sync stayed off because the connected receiver, Health access, or private storage is not ready."
                        backgroundSyncStatus = "Automatic sync is off until setup and private storage are ready."
                        return
                    }
                    do {
                        try backgroundSyncStore.setEnabledDurably(true)
                    } catch {
                        automaticSyncRuntime?.stopAdmission()
                        backgroundSyncEnabled = false
                        backgroundSyncRequestedEnabled = false
                        statusIsError = true
                        statusMessage = "Automatic sync stayed off because the enabled preference could not be saved."
                        backgroundSyncStatus = "Automatic sync is off; saving the enabled preference failed."
                        return
                    }
                    guard backgroundSyncPreferenceGeneration == preferenceGeneration,
                          backgroundSyncRequestedEnabled,
                          receiverIdentityMatches(
                              expectedGeneration: expectedReceiverGeneration,
                              expectedBindingID: expectedReceiverBindingID
                          ) else {
                        return
                    }
                    backgroundSyncEnabled = true
                    statusIsError = false
                    statusMessage = "Automatic sync is on. iOS decides when it can run."
                    backgroundSyncStatus = "Automatic sync is on. iOS decides when it can run."
                }
            } catch {
                guard self.backgroundSyncPreferenceGeneration == preferenceGeneration,
                      self.backgroundSyncRequestedEnabled else {
                    return
                }
                self.automaticSyncRuntime?.stopAdmission()
                self.backgroundSyncEnabled = false
                self.backgroundSyncRequestedEnabled = false
                self.statusIsError = true
                self.statusMessage = "Automatic sync stayed off because another private-state transition did not finish."
                self.backgroundSyncStatus = "Automatic sync is off; retry after the current transition finishes."
            }
        }
        automaticSyncPreferenceTask = enableTask
    }

    func setAutomaticSyncOwnerActive(_ isActive: Bool) {
        automaticSyncOwnerIsActive = isActive
    }

    internal var unconfirmedObserverRecovery: String?

    func needsObserverRecovery(scope: String) -> Bool {
        unconfirmedObserverRecovery == scope || backgroundSyncStore.needsObserverRecovery(scope: scope)
    }
    #if os(iOS)
    #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
    var beforeDirectSchedulingSnapshot: (() -> Void)?
    #endif
    #endif
    internal func noteBackgroundAutomaticSyncFailure(
        stage: AutomaticSyncDiagnosticFailureStage,
        error: Error,
        executionMode: HealthBridgeSyncExecutionMode
    ) {
        guard executionMode == .automatic else { return }
        let storageFailure = error as? SleepStorageOperationFailure
        let resolvedStage = error is DurablePayloadEnqueueFailure || storageFailure != nil
            ? .store : stage
        let underlyingError = storageFailure?.underlyingError ?? error
        #if canImport(HealthKit)
        if resolvedStage == .read, (underlyingError as? HKError)?.code == .errorDatabaseInaccessible {
            automaticReadPhase = .inaccessible
            outbox?.automaticSyncDiagnosticDraft?.noteLocked()
            if !automaticSyncDiagnosticsRevoked { automaticSyncDiagnosticStore.noteEvent(.lockedRead) }
        }
        #endif
        let failure = AutomaticSyncDiagnosticFailure.classified(
            stage: resolvedStage,
            isCancellation: underlyingError is CancellationError
        )
        backgroundAutomaticSyncFailure = failure
        outbox?.automaticSyncDiagnosticDraft?.noteLaneFailure(failure)
    }

    private func appendActivityLog(_ rawMessage: String, isError: Bool) {
        let trimmed = rawMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let sanitized = CompanionPrimaryStatusMessage.sanitized(from: trimmed, isError: isError)
        guard activityLogMessages.last?.hasSuffix(sanitized) != true else { return }
        let entry = "\(Self.activityLogTimeFormatter.string(from: Date())) — \(sanitized)"
        activityLogMessages.append(entry)
        if activityLogMessages.count > 30 {
            activityLogMessages.removeFirst(activityLogMessages.count - 30)
        }
    }

    private static let activityLogTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

}
