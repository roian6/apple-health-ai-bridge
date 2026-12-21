import Foundation
#if canImport(HealthKit)
import HealthKit
#endif
#if os(iOS)
import UIKit
#endif
import SwiftUI

private struct RejectedSleepBaselineOutboxItem: Error {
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

private enum CompanionPrivateStorageError: LocalizedError {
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

private enum MailboxDeliveryOperation: Hashable {
    case manualDelivery
    case selectFIFOHeadPhase
    case publishFIFOHead
    case reconcileFIFOHeadAcknowledgment
    case persistScanCheckpoint
}

private struct MailboxAckCheckpointWrite: Error {
    let startingCheckpoint: String?
    let checkpoint: String

    func canRetry(from current: String?) -> Bool {
        // A failed synchronization may already have changed the in-memory defaults.
        current == startingCheckpoint || current == checkpoint
    }
}

private struct MailboxDeliveryDiagnosticLine {
    enum FailureScope: Equatable {
        case item(String)
        case operation(MailboxDeliveryOperation)
        case unattributed
    }

    let message: String
    let failureGeneration: String?
    let scope: FailureScope?
    let checkpointWrite: MailboxAckCheckpointWrite?
    let itemOwnership: OutboxDeliveryOwnershipV1?

    static func summary(_ message: String) -> Self {
        Self(message: message, failureGeneration: nil, scope: nil, checkpointWrite: nil, itemOwnership: nil)
    }

    static func failure(
        for error: Error, generation: String, operation: MailboxDeliveryOperation?
    ) -> Self {
        let itemError = error as? ProductionMailboxItemDeliveryError
        let checkpointWrite = error as? MailboxAckCheckpointWrite
        let phase = itemError?.phase ?? (error as? ProductionMailboxDeliveryPhaseError)
        let reason = phase.map { "phase=\($0.diagnosticCode)" } ?? "error=mailbox_delivery_failed"
        let scope: FailureScope
        if let itemError {
            scope = .item(itemError.itemID)
        } else if checkpointWrite != nil {
            scope = .operation(.persistScanCheckpoint)
        } else if let operation {
            scope = .operation(operation)
        } else {
            scope = .unattributed
        }
        return Self(message: "Mailbox ACK diagnostics failed: \(reason).",
                    failureGeneration: generation, scope: scope, checkpointWrite: checkpointWrite,
                    itemOwnership: itemError?.ownership)
    }
}

private struct ReceiverSyncProgressScope: Equatable {
    let receiverBindingID: String
    let connectionGeneration: String
}

@MainActor
private final class TerminalBackgroundPayloadDrainResult {
    var value = false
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
    private enum ManualSyncLane: CaseIterable {
        case steps
        case dailyActivity
        case workouts
        case sleep
        case supportedQuantities
    }

    private enum ConnectionIssue {
        case invalidAddress
        case offline
        case unreachable
        case secureConnection
        case mailboxUnavailable

        var message: String {
            switch self {
            case .invalidAddress:
                return "Review the receiver address in Connection settings."
            case .offline:
                return "This iPhone is offline. Reconnect to your network, then try again."
            case .unreachable:
                return "The receiver could not be reached. Keep it running and check the network or VPN."
            case .secureConnection:
                return "The secure connection could not be verified. Check the receiver's HTTPS certificate."
            case .mailboxUnavailable:
                return "The encrypted iCloud mailbox is unavailable on this iPhone. Check iCloud Drive, then retry."
            }
        }
    }

    private enum ConnectionProbeResult {
        case reachable(String)
        case failed(String, issue: ConnectionIssue? = nil)
    }

    @MainActor
    private final class ManualSyncProcessor {
        private unowned let viewModel: HealthBridgeCompanionViewModel

        // A foreground pass can take several Sync Now taps. Remember only where to
        // resume collection in this process. The outbox still owns delivery and ACKs.
        private var paused: (scope: ReceiverSyncProgressScope, lanes: ArraySlice<ManualSyncLane>)?

        private var mailboxScope: ReceiverSyncProgressScope? {
            let settings = viewModel.settingsStore
            guard settings.activeTransport == .mailbox, let binding = settings.receiverBindingID else { return nil }
            return ReceiverSyncProgressScope(
                receiverBindingID: binding, connectionGeneration: settings.receiverSettingsGenerationToken
            )
        }

        init(viewModel: HealthBridgeCompanionViewModel) { self.viewModel = viewModel }

        func run(
            processPendingTypes: @escaping AutomaticSyncEngine.ProcessPendingTypes
        ) async -> Bool {
            do {
                #if os(iOS)
                if try viewModel.settingsStore.directUploadSnapshot() != nil {
                    return try await runDirect(processPendingTypes: processPendingTypes)
                }
                #endif
                let preflightSucceeded = try await viewModel.runWithExclusiveDirectOutboxTransfer {
                    await self.prepareManualSync()
                }
                defer {
                    if !viewModel.taskUIPublicationIsSuppressed {
                        viewModel.isSyncing = false
                    }
                }
                guard preflightSucceeded else { return false }
                let scope = mailboxScope
                if paused?.scope != scope { paused = nil }
                // Run the observer pre-pass once per manual pass. New observations
                // stay pending rather than repeatedly taking the next FIFO slot.
                if viewModel.automaticSyncRuntimeIsReady, paused == nil {
                    _ = try? await processPendingTypes()
                }
                guard !Task.isCancelled else { return false }
                return try await viewModel.runWithExclusiveDirectOutboxTransfer {
                    guard self.mailboxScope == scope else { return false }
                    return await self.performManualSync(scope: scope)
                }
            } catch is CancellationError { return false } catch {
                viewModel.statusIsError = true
                viewModel.statusMessage =
                    "Sync could not acquire private storage access: \(viewModel.describe(error))"
                return false
            }
        }

        #if os(iOS)
        private func runDirect(processPendingTypes: @escaping AutomaticSyncEngine.ProcessPendingTypes) async throws -> Bool {
            let vm = viewModel
            guard let original = try vm.settingsStore.directUploadSnapshot(),
                  vm.directApplicationState().active, vm.manualDirectForeground == nil else { return false }
            vm.manualDirectForeground = true
            defer {
                vm.manualDirectReceiptHeld = false
                vm.manualDirectForeground = nil
                if !vm.taskUIPublicationIsSuppressed { vm.isSyncing = false }
            }
            while !Task.isCancelled {
                let barrier = BackgroundURLSessionOutboxUploader.CollectionBarrier()
                defer { barrier.release() }
                var live = Set<String>()
                let result = try await vm.runWithExclusiveDirectOutboxTransfer(
                    reschedulePendingUploads: false,
                    retainBackgroundHead: {
                        live = try await vm.retainCurrentUploads(through: barrier)
                        return !live.isEmpty
                    }
                ) {
                    guard live.isEmpty, let current = try vm.settingsStore.directUploadSnapshot(), current == original,
                          vm.terminalPayloadActionAdmissionIsOpen, vm.canContinueManualDirect,
                          await self.prepareManualSync(), vm.canContinueManualDirect,
                          try vm.settingsStore.directUploadSnapshot() == original else { return false }
                    try vm.requireCurrentConnectionGeneration(original.generation)
                    self.paused = nil
                    // Keep the verified hold for this entire lease, even with
                    // automatic sync off. Status refreshes are best effort.
                    vm.manualDirectReceiptHeld = try !vm.heldReceiptIDs(binding: original.binding).isEmpty
                    // The preflight, dirty reads and manual FIFO share this
                    // lease. Steps must flush in place instead of reacquiring.
                    if vm.automaticSyncRuntimeIsReady {
                        vm.manualDirectPrepass = true
                        defer { vm.manualDirectPrepass = false }
                        _ = try await processPendingTypes()
                    }
                    try Task.checkCancellation()
                    guard vm.canContinueManualDirect else { return false }
                    return await self.performManualSync(scope: nil)
                }
                guard !live.isEmpty else { return result }
                guard vm.canContinueManualDirect else { return false }
                barrier.release()
                vm.statusMessage = "Sync will continue when the current uploads finish."
                try await vm.waitForManualUploadOwners(binding: original.binding, generation: original.generation)
            }
            return false
        }
        #endif

        private func prepareManualSync() async -> Bool {
            guard viewModel.canSendConnectionTest else {
                viewModel.statusIsError = true
                viewModel.statusMessage = "Local bridge settings are incomplete. Connect or save settings before syncing."
                return false
            }
            guard viewModel.canSyncHealthData else {
                viewModel.statusIsError = true
                viewModel.statusMessage = viewModel.missingObservationOrder?.localizedDescription
                    ?? viewModel.describe(ReceiverPairingStateError.enrollmentRequired)
                return false
            }
            do {
                try await viewModel.preparePrivateStorageForUploadAdmission()
            } catch {
                viewModel.refreshPendingOutboxCount()
                viewModel.statusIsError = true
                viewModel.statusMessage = "Sync is blocked until private storage is recovered: \(viewModel.describe(error))"
                return false
            }

            guard viewModel.canContinueManualDirect else { return false }
            viewModel.isSyncing = true
            viewModel.statusIsError = false
            viewModel.statusMessage = "Starting sync for allowed Apple Health data."
            let result = await viewModel.checkReceiverHealth()
            guard !Task.isCancelled, !viewModel.taskUIPublicationIsSuppressed else { return false }
            switch result {
            case .reachable:
                return true
            case .failed(let message, let issue):
                viewModel.statusIsError = true
                viewModel.statusMessage = "Sync stopped: \(message)"
                viewModel.connectionIssue = issue
                return false
            }
        }

        private func performManualSync(scope: ReceiverSyncProgressScope?) async -> Bool {
            var remaining = paused?.lanes ?? ManualSyncLane.allCases[...]
            var heldTypes = Set<String>()
            var stagedOnly = false
            if viewModel.settingsStore.activeTransport == .directHTTP,
               let binding = viewModel.settingsStore.healthUploadBindingID,
               let outbox = viewModel.outbox, outbox.hasStagedSizeHold,
               let queued = try? outbox.pendingItems(),
               let types = try? outbox.stagedDirectTypes(for: binding), !types.isEmpty {
                heldTypes = types
                stagedOnly = queued.isEmpty
            }
            if !stagedOnly && (viewModel.pendingOutboxCount > 0 || viewModel.hasPendingManualMailboxRetry) {
                guard await viewModel.flushPendingOutbox(executionMode: .foreground) else {
                    viewModel.statusMessage = "Sync stopped: \(viewModel.statusMessage)"
                    return false
                }
                if await viewModel.shouldStopManualSyncForPendingMailboxAcknowledgment() {
                    if let scope, scope == mailboxScope, !viewModel.statusIsError {
                        paused = (scope, remaining)
                    }
                    viewModel.statusIsError = false
                    viewModel.statusMessage = "Sync paused while the encrypted iCloud mailbox waits for authenticated receiver confirmation. Queued uploads: \(viewModel.pendingOutboxCount)."
                    return false
                }
            }

            // Flush independent work first. A new manual read cannot assume
            // that the held upload advanced its HealthKit cursor.
            if viewModel.manualDirectReceiptHeld {
                viewModel.noteDirectHold(.legacyReceipt)
                return false
            }
            paused = nil
            while let lane = remaining.popFirst() {
                guard viewModel.canContinueManualDirect else { return false }
                if lane == .steps && heldTypes.contains("steps")
                    || lane == .dailyActivity && !heldTypes.isDisjoint(with: HealthBridgeBackgroundSync.dailyActivityTypeCodes)
                    || lane == .workouts && heldTypes.contains(HealthBridgeHealthType.workouts.typeCode)
                    || lane == .sleep && heldTypes.contains(HealthBridgeHealthType.sleepAnalysis.typeCode) { continue }
                guard scope == mailboxScope else { return false }
                guard !viewModel.hasPendingPairing, !Task.isCancelled else {
                    viewModel.statusIsError = true
                    viewModel.statusMessage =
                        "Sync stopped because pairing recovery is in progress."
                    return false
                }
                guard await runManualLane(lane, scope: scope, remaining: &remaining) else { return false }
            }

            if viewModel.acceptedFinalizationHold?.reason == .proofMissing,
               let message = viewModel.acceptedFinalizationRecoveryMessage {
                viewModel.statusIsError = true
                viewModel.statusMessage = message
                return false
            }
            if !heldTypes.isEmpty {
                viewModel.statusIsError = true
                viewModel.statusMessage = BatchSizeError.oversizedPendingUpload.localizedDescription
                return false
            }
            let completion = CompanionSyncNowCompletion.summary(
                pendingOutboxCount: viewModel.pendingOutboxCount
            )
            viewModel.statusIsError = completion.isError
            viewModel.statusMessage = completion.message
            return !Task.isCancelled && !completion.isError
        }

        private func runManualLane(
            _ lane: ManualSyncLane,
            scope: ReceiverSyncProgressScope?,
            remaining: inout ArraySlice<ManualSyncLane>
        ) async -> Bool {
            var resumeSleep = false
            guard await execute(lane, onSleepPagePending: { resumeSleep = true }), !viewModel.statusIsError else {
                viewModel.statusMessage = "Sync stopped: \(viewModel.statusMessage)"
                return false
            }
            // A full page needs another read after its authenticated ACK.
            // If reconciliation consumes the ACK now, the loop resumes here.
            if resumeSleep { remaining.insert(.sleep, at: remaining.startIndex) }
            var published = false
            if viewModel.pendingOutboxCount > 0,
               viewModel.settingsStore.activeTransport == .mailbox {
                let mailboxResult = await viewModel.reconcileMailboxDeliveryIfNeeded(
                    at: .afterDurableEnqueue
                )
                published = mailboxResult.lifecycleSucceeded
                if mailboxResult.isTerminalHold {
                    viewModel.statusMessage = "Sync stopped: \(viewModel.statusMessage)"
                    return false
                }
            }
            let waiting = await viewModel.shouldStopManualSyncForPendingMailboxAcknowledgment()
            if waiting || (resumeSleep && viewModel.pendingOutboxCount > 0) {
                if published, let scope, scope == mailboxScope, !remaining.isEmpty, !Task.isCancelled {
                    paused = (scope, remaining)
                }
                viewModel.statusIsError = false
                viewModel.statusMessage = "Sync paused after durably publishing one FIFO head to the encrypted iCloud mailbox. Receiver confirmation remains pending: \(viewModel.pendingOutboxCount)."
                return false
            }
            return true
        }
        private func execute(_ lane: ManualSyncLane, onSleepPagePending: () -> Void) async -> Bool {
            switch lane {
            case .steps:
                _ = await viewModel.syncRecentStepCounts()
            case .dailyActivity:
                _ = await viewModel.syncDailyActivityAggregates()
            case .workouts:
                _ = await viewModel.syncAnchoredWorkoutChanges()
            case .sleep:
                _ = await viewModel.syncRecentSleepSessions(deferMissingProof: true, onPagePending: onSleepPagePending)
            case .supportedQuantities:
                await viewModel.syncSupportedQuantityMetrics()
            }
            return !viewModel.statusIsError
        }
    }

    @Published var receiverURLString: String
    @Published var bearerToken: String
    @Published private(set) var receiverSettingsSaved: Bool
    struct ConnectionCheckNotice {
        let message: String
        let isError: Bool
        fileprivate let generation: String
    }
    @Published private var lastConnectionCheck: ConnectionCheckNotice?
    var connectionCheckNotice: ConnectionCheckNotice? {
        guard let lastConnectionCheck,
              lastConnectionCheck.generation == settingsStore.receiverSettingsGenerationToken else {
            return nil
        }
        return lastConnectionCheck
    }
    @Published private var publishedStatusIsError = false
    @Published private var connectionIssue: ConnectionIssue?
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
    @Published private var inlineUploadActive = false
    @Published private var backgroundActivity = (inFlight: 0, settling: false)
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

    private func publishDiagnostic(_ record: AutomaticSyncDiagnosticRecord) {
        diagnosticsRevision += 1
        publishLanes(record.latestLaneSummary)
        if showingTimings, record.runOutcome != .accepted { showActivityDiagnostics(advanced: true, timings: true) }
    }

    // Reset and connection changes await tracked tasks with admission closed.
    // Their cleanup must not start another checkpoint behind the revoked writer.
    private var automaticSyncDiagnosticsRevoked: Bool {
        terminalRecoveryRequestIsActive || taskUIPublicationIsSuppressed
    }

    private func invalidateActivityDiagnostics() {
        diagnosticsRevision += 1
        automaticSyncDiagnosticStore.invalidateTimings()
        if !automaticSyncTimingSummary.isEmpty { automaticSyncTimingSummary = "" }
        publishLanes("No automatic-sync lane diagnostic recorded.")
    }

    private var inFlightCount: Int {
        if usesMailboxTransport { return hasPublishedMailboxItem ? 1 : 0 }
        return backgroundInFlightCount + (inlineUploadActive ? 1 : 0)
    }

    private func refreshBackgroundActivity(pendingItems: [FileOutboxItem]? = nil, reportHold: Bool = false) {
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

    @Published private var hasPublishedMailboxItem = false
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
    @Published private(set) var hasPendingSleepTransition = false
    @Published private var acceptedFinalizationHold: AcceptedFinalizationHold?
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
    @Published private(set) var hasPendingOutboxDeletion = false
    @Published private(set) var hasPendingPrivateStorageRecovery = false
    @Published private(set) var hasTransientPrivateStorageFailure = false
    @Published var pairingImportText = ""
    @Published var pairingInputError: ReceiverPairingBundleError?
    @Published private(set) var setupLinkReplacementFailure: String?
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
    private var pairingStoreUnreadable = false
    private(set) var hasPendingPairing: Bool {
        get { publishedHasPendingPairing }
        set {
            guard !taskUIPublicationIsSuppressed else { return }
            publishedHasPendingPairing = newValue
        }
    }
    @Published private(set) var pairingFailurePresentation:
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
    var automaticSyncRegistrationLine: String {
        guard let registration = backgroundSyncStore.lastRegistration else {
            return "No background-delivery registration attempt recorded."
        }
        return registration.succeeded
            ? "Background delivery registration completed."
            : "Background delivery registration is pending or has failures."
    }
    var automaticSyncScheduleLine: String {
        guard let schedule = backgroundSyncStore.lastTaskSchedule else {
            return "No BG app refresh request recorded."
        }
        switch schedule.status {
        case "submitted":
            return "BG app refresh request submitted."
        case "skipped":
            return "BG app refresh request was not submitted."
        case "failed":
            return "BG app refresh request submission failed."
        default:
            return "BG app refresh request status is unavailable."
        }
    }
    var directProcessingScheduleLine: String {
        switch backgroundSyncStore.lastDirectProcessingSchedule?.status {
        case "submitted": return "Direct background processing request submitted."
        case "failed": return "Direct background processing request failed."
        default: return "No Direct background processing request recorded."
        }
    }
    var automaticSyncWakeLine: String {
        guard let wake = backgroundSyncStore.lastWakeEvent else {
            return "No automatic-sync wake recorded."
        }
        switch wake.source {
        case "healthkit_observer":
            return "HealthKit observer wake recorded."
        case "bg_app_refresh":
            return "BG app refresh wake recorded."
        case AutomaticSyncDiagnosticWakeSource.directProcessing.rawValue:
            return "Direct background processing wake recorded."
        default:
            return "Automatic-sync wake recorded."
        }
    }
    var automaticSyncRunLine: String {
        backgroundSyncStore.lastRun?.userVisibleSummary
            ?? "No completed or interrupted automatic-sync run recorded."
    }
    @Published var healthPermissionsRequested: Bool

    @Published var healthPermissionNotice = ""
    @Published private(set) var nutritionNotice = ""
    @Published var healthPermissionNoticeIsError = false
    @Published var isRequestingHealthPermissions = false
    @Published var isCheckingConnection = false
    @Published var isSyncing = false
    @Published private(set) var automaticSyncOwnerIsActive = false
    @Published var healthHistoryDepth: HealthHistoryDepth
    @Published var historicalBackfillState: HealthHistoricalBackfillState
    @Published private(set) var activityLogMessages: [String]
    @Published private(set) var mailboxKeyDiagnosticState: MailboxKeyDiagnosticState
    @Published private var mailboxDeliveryDiagnosticLines: [MailboxDeliveryDiagnosticLine] = []
    @Published private(set) var automaticSyncLaneDiagnosticLine: String

    private var foregroundCatchUpTask: Task<Void, Never>?
    private var foregroundMailboxOpportunityConsumed = false
    private var foregroundMailboxSceneIsActive = false
    @Published private var bootstrapTask: Task<Void, Never>?
    private var bootstrapAttemptID: UUID?
    private var bootstrapWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var bootstrapRetryGeneration: UInt64 = 0
    @Published private var terminalRecoveryRequestIsActive = false
    private var pairingTask: Task<Void, Never>?
    private var pairingAttemptID: UUID?
    private var pairingOperationKind: PairingOperationCategory?
    private let pairingRequestEpoch = PairingRequestEpoch()
    private var backgroundOutboxSchedulingTask: Task<Void, Never>?
    private var backgroundOutboxSchedulingID: UUID?
    private var backgroundOutboxSchedulingWaiters: [
        UUID: (schedulingID: UUID, completion: AsyncStream<Void>.Continuation)
    ] = [:]
    private var trackedSyncTasks: [UUID: Task<Void, Never>] = [:]
    private var directOutboxTransferRequestCount = 0
    private var manualDirectPrepass = false
    private var manualDirectReceiptHeld = false
    // A scene exit ends this pass even if UIKit reports active again before
    // a suspended health check or query returns. Already sealed work can drain.
    private var manualDirectForeground: Bool?
    private var canContinueManualDirect: Bool {
        #if os(iOS)
        if let manualDirectForeground {
            let state = directApplicationState()
            return manualDirectForeground && state.active && state.remaining > 0
        }
        #endif
        return true
    }
    #if os(iOS)
    private var backgroundUploader = BackgroundURLSessionOutboxUploader.shared

    private var manualUploadWaiter: AsyncStream<Void>.Continuation?

    private func waitForManualUploadOwners(binding: String, generation: String) async throws {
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
    private var automaticDirectOwner: UUID?
    private var directOpportunity: AutomaticSyncEngine.Opportunity?
    private var leftForeground = false
    private var requiresHandoff: Bool {
        guard let directOpportunity else { return false }
        return leftForeground || directExecutionContext(directOpportunity, directApplicationState().active) == .limited
    }
    private var drainForegroundPack: (@MainActor () throws -> Void)?
    private var automaticDirectHandoff: (@MainActor () async -> Bool)?
    private var transitionHandoff: Task<Bool, Never>?
    private var inlineTransfer: Task<ReceiverUploadResult, Error>?
    #else
    private var requiresHandoff: Bool { false }
    #endif
    var inlineTimeLimit: TimeInterval = 25
    var directRetryNow: () -> Date = Date.init
    private var reservedDirectTurn: String?
    private var deferredTurnCandidates: Set<String>?
    private var inlineDeadline: ContinuousClock.Instant?
    private var inlineRemaining: Int?
    private var retainedOwners = Set<String>()
    private var directPacker: DirectBatchPacker?
    private var sealedSequences = 0
    private var sealedFiles = 0
    private var activeLaunch = false
    private var limitedDailyLane: String?
    var canStartDirectRead: Bool {
        guard protectedDataAvailable(), canContinueManualDirect else { return false }
        guard let directPacker else { return true }
        // Active launches can drain successive windows as uploads retire.
        // Never truncate a factory sequence to fit a collection budget.
        if activeLaunch { return !requiresHandoff && (try? directHighWater()) == false }
        // An overdue shared-anchor read needs two files. Leave its daily
        // slot free until raw is acknowledged and the second pass begins.
        let reserveDaily = reservedDirectTurn == "steps" && automaticDirectRawStepsGeneration != nil
            && automaticDirectReentryTypes == nil
        let limit = requiresHandoff ? AutomaticReadPlan.fileLimit : (reserveDaily ? 3 : 4)
        #if os(iOS)
        if requiresHandoff {
            guard directApplicationState().remaining > 0.5, (try? directHighWater()) == false else { return false }
        }
        #endif
        return sealedSequences < limit && sealedFiles + directPacker.files.count < limit
    }
    private var collectingGenerations: [String: Int] = [:]
    private var automaticDirectPendingTypes: Set<String>?
    private var automaticDirectReentryTypes: Set<String>?
    private var automaticDirectDeferredTypes: Set<String> = []
    private var automaticDirectRawStepsGeneration: Int?
    private var bootstrapCompleted = false
    private var backgroundSyncPreferenceGeneration: UInt64 = 0
    private var automaticSyncPreferenceTask: Task<Void, Never>?
    private var automaticSyncDisableCleanupTask: Task<Bool, Never>?
    private var terminalTaskUIPublicationSuppressionDepth = 0
    private var taskUIPublicationIsSuppressed: Bool {
        terminalTaskUIPublicationSuppressionDepth > 0
    }
    private var terminalRequestLifecycleSnapshot: TerminalRequestLifecycleSnapshot {
        TerminalRequestLifecycleSnapshot(
            requestIsActive: terminalTransitionRequestIsActive,
            publicationIsSuppressed: taskUIPublicationIsSuppressed,
            payloadAdmissionIsOpen: connectionTerminalBarrier.admissionIsOpen
        )
    }
    private var terminalUserActionAdmissionIsOpen: Bool {
        !terminalRecoveryRequestIsActive
            && terminalRequestLifecycleSnapshot.admitsUserAction
    }
    private var terminalPayloadActionAdmissionIsOpen: Bool {
        !terminalRecoveryRequestIsActive
            && terminalRequestLifecycleSnapshot.admitsPayloadAction
    }
    @Published private(set) var backgroundSyncRequestedEnabled: Bool
    private var outboxIdentityMigrationReady: Bool
    private var privateStorageAdmissionReady = false
    private var privateStoragePreparations = 0
    private var missingObservationOrder: FileOutbox.MissingObservationOrder?
    private let directOutboxTransferGate = AsyncExclusiveAccessGate()
    #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
    let terminalTransitionRequestGateForTesting = AsyncExclusiveAccessGate()
    private lazy var terminalTransitionRequestCoordinator = TerminalRequestCoordinator(gate: terminalTransitionRequestGateForTesting)
    #else
    private let terminalTransitionRequestCoordinator = TerminalRequestCoordinator()
    #endif
    @Published private(set) var terminalTransitionRequestIsActive = false
    private let connectionTerminalBarrier = ReceiverConnectionTerminalBarrier()
    private let encoder = HealthBridgeBatchEncoder()
    private let receiverClient: ReceiverClient
    private let settingsStore: ReceiverSettingsStore
    private let pairingStateStore: ReceiverPairingStateStore
    private let nativeMailboxIO: NativeMailboxPairingIO?
    private lazy var pairingCoordinator = ReceiverPairingCoordinator(
        client: receiverClient, stateStore: pairingStateStore, settingsStore: settingsStore,
        observationOutbox: { [weak self] in self?.outbox },
        mailboxKeyStore: mailboxKeyStore, nativeMailboxIO: nativeMailboxIO
    )
    private let mailboxKeyStore: MailboxKeyStore
    private let backgroundSyncStore: BackgroundSyncSettingsStore
    private let automaticSyncDiagnosticStore: AutomaticSyncDiagnosticStore
    private let healthPermissionRequestStore: CompanionHealthPermissionRequestStore
    private let healthHistoryDepthStore: HealthHistoryDepthSelectionStore
    private let historicalBackfillStateStore: HealthHistoricalBackfillStateStore
    private let quantityObservationStore: QuantityObservationStore
    private let coreLaneUploadProofStore: CoreLaneUploadProofStore
    private let acceptedTransferStore: LastAcceptedTransferObservationStore
    private var outbox: FileOutbox?
    private let outboxDirectoryURL: URL?
    private var cursorStore: FileSyncCursorStore?
    private let cursorStoreFileURL: URL?
    private var cursorStateNeedsRecovery = false
    private var connectionStateNeedsRecovery = false
    private var sleepManifestStore: SleepSyncManifestStoring?
    private let sleepManifestFileURL: URL?
    private let sleepResetEpochStore: SleepResetEpochStore
    private let sleepSyncPreparer: AnchoredSleepSyncPreparer
    var observeSleepOutboxPayloadReadForTesting: @Sendable () -> Void = {}
    #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
    var observeSleepEnqueueAttemptForTesting: @MainActor () -> Void = {}
    #endif
    private let readAnchoredSleepChanges: (@MainActor (
        String?, Date?, Date
    ) async throws -> HealthKitAnchoredSleepChanges)?
    private let readAnchoredStepChanges: (@MainActor (
        String?, Date?, Date
    ) async throws -> HealthKitAnchoredStepChanges)?
    private let readAnchoredWorkoutChanges: (@MainActor (
        String?, Date?, Date
    ) async throws -> HealthKitAnchoredWorkoutChanges)?
    private let readWorkoutHistory: (@MainActor (Date, Date) async throws -> [HealthKitWorkoutSummary])?
    private let automaticSyncEligibleTypeCodesForTesting: [String]?
    private let readDailyActivityAggregates: (@MainActor (
        [String], Date, Date, Calendar
    ) async throws -> [HealthKitDailyActivityAggregate])?
    private let readAnchoredQuantityChanges: (@MainActor (
        String, String?, Date?, Date
    ) async throws -> HealthKitAnchoredQuantityChanges)?
    private let requestProjectionReadAuthorization: (@MainActor ([String]) async throws -> Void)?
    private let scheduleDirectBackgroundUploads: (@MainActor () async throws -> DirectUploadPublication)?
    private let retainedBackgroundUploadOwnership: (@MainActor (
        String, String, String
    ) async -> Bool)?
    private let cancelInheritedLegacyUploads: @MainActor () async -> BackgroundUploadCancellationResult
    private let terminalBackgroundPayloadDrain: (@MainActor () async -> Bool)?
    private let platformBackgroundPayloadDrain: (@MainActor () async -> Bool)?
    private let productionMailboxDelivery: (@MainActor () throws -> ProductionMailboxDelivery)?
    private let terminalRecoveryDrainTimeoutNanoseconds: UInt64
    private var sleepSourceKey: String?
    private lazy var manualSyncProcessor = ManualSyncProcessor(viewModel: self)
    private weak var automaticSyncRuntime: AutomaticSyncRuntime?
    private var backgroundAutomaticSyncFailure: AutomaticSyncDiagnosticFailure?
    var protectedDataAvailable: () -> Bool = {
        #if os(iOS)
        UIApplication.shared.isProtectedDataAvailable
        #else
        true
        #endif
    }

    // Scoped to the current collection only. No subsequent grant consults it.
    private enum AutomaticReadPhase { case idle, started, inaccessible }
    private var automaticReadPhase = AutomaticReadPhase.idle
    private var readInterruptedByProtection: Bool { automaticReadPhase == .inaccessible }

    private var protectedDataUnlockedAt: Date?
    private var selectedProbes: Set<String>?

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

    private var backgroundAutomaticSyncQuerySucceeded = false
    private var backgroundAutomaticSyncUnknownStatistics = false
    private var lastOutboxNotice = ""
    #if canImport(HealthKit)
    private var automaticSyncActiveObserverCount = 0
    private var backgroundDeliveryRegistrationExpectedCount = 0
    private var backgroundDeliveryRegistrationResults: [String: Bool] = [:]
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

    private var committedMailboxBindingID: String? {
        guard let savedBearerToken = try? settingsStore.loadBearerToken() else { return nil }
        return try? Self.validatedMailboxBindingID(
            settingsStore: settingsStore,
            mailboxKeyStore: mailboxKeyStore,
            bearerToken: savedBearerToken
        )
    }

    private var committedReceiverSettingsAreComplete: Bool {
        guard let bearerToken = try? settingsStore.loadBearerToken(),
              settingsStore.receiverBindingID != nil else {
            return false
        }
        return Self.receiverSettingsAreComplete(
            urlString: settingsStore.receiverURLString,
            bearerToken: bearerToken
        ) || committedMailboxBindingID != nil
    }

    private var automaticSyncEnablePrerequisitesReady: Bool {
        localAutomaticSyncPrerequisitesReady
            && !hasPendingPairing
            && committedReceiverSettingsAreComplete
            && settingsStore.healthUploadBindingID != nil
    }

    private var localAutomaticSyncPrerequisitesReady: Bool {
        bootstrapCompleted
            && healthPermissionsRequested
            && outboxIdentityMigrationReady
            && privateStorageAdmissionReady
            && !(outbox?.destructiveRecoveryIsRequested ?? false)
            && connectionTerminalBarrier.admissionIsOpen
    }

    private var automaticSyncReady: Bool {
        automaticSyncEnablePrerequisitesReady
            && !terminalTransitionRequestIsActive
            && !taskUIPublicationIsSuppressed
            && backgroundSyncRequestedEnabled
    }

    var automaticSyncToggleIsOn: Bool {
        backgroundSyncRequestedEnabled
    }

    var canSaveReceiverSettings: Bool {
        !taskUIPublicationIsSuppressed
            && connectionTerminalBarrier.admissionIsOpen
            && Self.receiverSettingsAreComplete(
                urlString: receiverURLString,
                bearerToken: bearerToken
            )
    }

    var canSendConnectionTest: Bool {
        !taskUIPublicationIsSuppressed
            && connectionTerminalBarrier.admissionIsOpen
            && !hasPendingPairing
            && receiverSettingsSaved
            && (canSaveReceiverSettings || committedMailboxBindingID != nil)
    }

    var canChangeAutomaticSyncSetting: Bool {
        backgroundSyncRequestedEnabled
            || backgroundSyncEnabled
            || (terminalUserActionAdmissionIsOpen && canSyncHealthData)
    }

    private var canSyncHealthData: Bool {
        canSendConnectionTest && missingObservationOrder == nil && settingsStore.healthUploadBindingID != nil
    }

    var backgroundRefreshSchedulingAdmissionIsOpen: Bool {
        terminalPayloadActionAdmissionIsOpen && automaticSyncReady
    }

    var backgroundRefreshConnectionGeneration: String {
        settingsStore.receiverSettingsGenerationToken
    }

    enum DirectProcessingWork: Equatable {
        case empty, pending, unavailable
        case held(FileOutbox.DirectHold)
    }

    // Evidence is a scheduling hint only. The finalizer must still prove the
    // exact item, binding, generation and committed manifest before cleanup.
    private enum LegacySleepEvidence { case unreadable, mismatch, candidate(String) }
    private var legacySleepEvidence: (
        revision: SleepSyncStorageRevision, binding: String?, generation: String, evidence: LegacySleepEvidence
    )?

    struct ProcessingSnapshot {
        var work: DirectProcessingWork
        var generation: String?
        var ready: Set<String> = []
        var pending: Set<String> = []
        var nextDue: Date?
        var sealed = false
        var accepted = false
        var transferHold: FileOutbox.DirectHold?
        var orphanSleep = false
        var sleepSuccessor = false
        var revalidateSleep = false
        var recovery = false

        var needsNetwork: Bool {
            sealed && transferHold == nil && ready.isEmpty && !accepted && !orphanSleep && !recovery && !revalidateSleep
        }
    }

    var canRevalidateBackgroundWork: Bool {
        terminalPayloadActionAdmissionIsOpen && automaticSyncLaunchPreparationIsAllowed
            && backgroundSyncRequestedEnabled && backgroundSyncEnabled
            && !terminalTransitionRequestIsActive && !taskUIPublicationIsSuppressed
            && outbox?.destructiveRecoveryIsRequested != true
    }

    // Report the corrective action for held files even when an independent
    // dirty lane can still be collected by a processing grant.
    var directProcessingWork: DirectProcessingWork {
        let snapshot = directProcessingSnapshot()
        if let hold = snapshot.transferHold { return .held(hold) }
        return snapshot.work
    }
    var hasQueuedDirectUploads: Bool {
        let snapshot = directProcessingSnapshot()
        return snapshot.work == .pending && snapshot.transferHold == nil && (snapshot.sealed || snapshot.accepted)
    }

    var grantWillReconcileFallback: Bool { automaticSyncRuntime?.isPreparingProcessingGrant == true }

    func prepareRetrySummary() async {
        guard protectedDataAvailable(), canRevalidateBackgroundWork, privateStorageAdmissionReady else { return }
        // A miss or an interrupted transaction is classified by the same
        // recovery-aware snapshot below, never treated as an empty outbox.
        try? await outbox?.prepareDirectQueue()
    }

    func directProcessingSnapshot() -> ProcessingSnapshot {
        var snapshot = ProcessingSnapshot(work: .empty)
        guard canRevalidateBackgroundWork else { return snapshot }
        do {
            if pairingStoreUnreadable { try readPendingPairingState() }
            guard !hasPendingPairing, let scope = try settingsStore.directProcessingConnection() else { return snapshot }
            snapshot.generation = scope.generation
            if outbox?.requiresLegacyDirectDrain == true {
                snapshot.work = .held(.legacyLedger)
                return snapshot
            }
            guard outboxIdentityMigrationReady, privateStorageAdmissionReady, let outbox else {
                // A scheduler snapshot during normal validation must not discard
                // the uploader's refill permission or its deferred wake.
                if privateStoragePreparations == 0 || !outboxIdentityMigrationReady || outbox == nil {
                    automaticSyncRuntime?.suspendUploadAdmission()
                }
                snapshot.work = .unavailable
                return snapshot
            }
            try inspectWork(&snapshot, outbox: outbox, scope: scope, now: directRetryNow())
        } catch {
            privateStorageAdmissionReady = false
            hasTransientPrivateStorageFailure = true
            automaticSyncRuntime?.suspendUploadAdmission()
            snapshot.work = .unavailable
            snapshot.recovery = true
        }
        return snapshot
    }

    private func inspectWork(
        _ snapshot: inout ProcessingSnapshot, outbox: FileOutbox,
        scope: (binding: String, generation: String), now: Date
    ) throws {
        let items = try outbox.pendingItems()
        guard items.allSatisfy({ $0.receiverIdentity == scope.binding }) else { return }
        let pending = try backgroundSyncStore.loadPendingObserverTypeCodeGenerations()
        let files = try outbox.directScheduleEvidence(items, generation: scope.generation, now: now)
        let sleep = HealthBridgeHealthType.sleepAnalysis.typeCode
        var blocked = files.leased
        if let staged = try outbox.stagedDirectTypes(for: scope.binding) { blocked.formUnion(staged) }
        else { blocked.formUnion(pending.keys) }
        let proofMissing = try sleepFinalizationHold(in: outbox)?.reason == .proofMissing
        if proofMissing { blocked.insert(sleep) }
        guard let sleepManifestStore else { throw CompanionPrivateStorageError.sleepManifestUnavailable }
        let revision = try sleepManifestStore.revisionForSync()
        let journal = revision.hasPendingJournal
        var unreadableSleep = false
        if proofMissing, journal, revision.hasManifest {
            let checked = legacySleepEvidence.flatMap {
                $0.revision == revision && $0.binding == scope.binding && $0.generation == scope.generation
                    ? $0.evidence : nil
            }
            if case .unreadable = checked { unreadableSleep = true }
            snapshot.revalidateSleep = try outbox.directFinalizationRecordReady(receiverIdentity: scope.binding) {
                record, unchecked, intent in
                guard record.isDirectSleepRecord, !unchecked.isEmpty, intent == nil else { return false }
                switch checked {
                case .mismatch, .unreadable: return false
                case .candidate(let id): return unchecked.contains(id)
                case nil: return true
                }
            } != nil
        }
        snapshot.sleepSuccessor = try backgroundSyncStore.hasSleepSuccessor()
        snapshot.orphanSleep = journal && !blocked.contains(sleep)
        snapshot.recovery = needsObserverRecovery(scope: scope.generation)
        snapshot.sealed = !items.isEmpty
        snapshot.accepted = try outbox.directFinalizationRecordReady(receiverIdentity: scope.binding) { record, unchecked, intent in
            intent != nil || !record.isDirectSleepRecord || unchecked.isEmpty
        } != nil
        var deadlines = backgroundSyncStore.readDeadlines(pending, now: now)
        _ = try outbox.projectionProbePriorities(
            receiverBindingID: scope.binding, sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey,
            pending: pending, history: healthHistoryDepthStore.historyDepth, now: now,
            calendar: .current, unlockedAt: protectedDataUnlockedAt
        ) { type, date in deadlines[type] = max(date, deadlines[type] ?? date) }
        snapshot.pending = Set(pending.keys)
        if journal || snapshot.sleepSuccessor { snapshot.pending.insert(sleep) }
        let independent = snapshot.pending.subtracting(blocked)
        snapshot.pending.formUnion(files.leased)
        snapshot.ready = independent.subtracting(deadlines.keys)
        var hold = try outbox.directHold(items, generation: scope.generation, receiptIDs: heldReceiptIDs(binding: scope.binding))
        if proofMissing && items.isEmpty && !snapshot.revalidateSleep { hold = hold ?? .legacyReceipt }
        snapshot.transferHold = snapshot.accepted ? nil : hold
        let canRead = !snapshot.ready.isEmpty || snapshot.recovery || snapshot.orphanSleep || snapshot.revalidateSleep
        // A rejected or oversized file cannot claim the next opportunity
        // for another lane. Connection-wide barriers still fence the grant.
        if !snapshot.accepted, let hold, hold == .credentials || hold == .sleepGeneration {
            snapshot.work = .held(hold)
            return
        }
        let transferable = snapshot.sealed && hold == nil
        if !canRead && !snapshot.accepted && (!transferable || files.due != nil) {
            var future = independent.compactMap { deadlines[$0] }
            if transferable, let due = files.due { future.append(due) }
            snapshot.nextDue = future.min()
        }
        if unreadableSleep && !canRead && !snapshot.accepted && !transferable {
            snapshot.work = .unavailable
            snapshot.transferHold = nil
            snapshot.recovery = true
        } else if canRead || snapshot.accepted || transferable || snapshot.nextDue != nil {
            snapshot.work = .pending
        } else if let hold {
            snapshot.work = .held(hold)
        }
    }

    func noteDirectHold(_ reason: FileOutbox.DirectHold) {
        guard terminalPayloadActionAdmissionIsOpen else { return }
        statusIsError = true
        statusMessage = reason.correctiveAction
        backgroundSyncStatus = statusMessage
    }

    func noteDirectProcessingSchedule(submitted: Bool) {
        guard terminalPayloadActionAdmissionIsOpen else { return }
        let failure = "Direct background processing request failed."
        let summary = submitted ? "Direct background processing request submitted." : failure
        backgroundSyncStore.recordDirectProcessingSchedule(at: Date(), submitted: submitted, summary: summary)
        if !submitted || backgroundSyncStatus == failure { backgroundSyncStatus = summary }
    }

    var canImportPairingText: Bool {
        !taskUIPublicationIsSuppressed
            && connectionTerminalBarrier.admissionIsOpen
            && privateStorageAdmissionReady
            && !hasPendingPrivateStorageRecovery
            && !isPairing
            && !pairingImportText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var canRedeemManualPairing: Bool {
        !taskUIPublicationIsSuppressed
            && connectionTerminalBarrier.admissionIsOpen
            && privateStorageAdmissionReady
            && !hasPendingPrivateStorageRecovery
            && !isPairing
            && !manualPairingServer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !manualPairingCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var canResetLostMailboxConnectionKey: Bool {
        guard mailboxKeyDiagnosticState == .lost,
              terminalUserActionAdmissionIsOpen,
              bootstrapTask == nil,
              pairingTask == nil,
              foregroundCatchUpTask == nil,
              backgroundOutboxSchedulingTask == nil,
              trackedSyncTasks.isEmpty,
              directOutboxTransferRequestCount == 0,
              (try? settingsStore.receiverSettingsAreCleared()) == true,
              (try? pairingCoordinator.hasPendingPairing()) == false,
              trustedPendingOutboxCount() == 0,
              outbox?.destructiveRecoveryIsRequested == false else {
            return false
        }
        return true
    }

    var mailboxKeyLifecycleLabel: String {
        MailboxKeyLifecyclePresentation.label(mailboxKeyDiagnosticState)
    }

    var mailboxKeyLifecycleDetail: String {
        MailboxKeyLifecyclePresentation.detail(mailboxKeyDiagnosticState)
    }

    var canSyncStepCounts: Bool { canSyncHealthData }
    var canSyncWorkouts: Bool { canSyncHealthData }
    var canSyncSleep: Bool { canSyncHealthData }

    var setupSnapshot: CompanionSetupSnapshot {
        CompanionSetupSnapshot(
            receiverURLString: receiverSettingsSaved ? receiverURLString : "",
            hasBearerToken: receiverSettingsSaved
                && !bearerToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            healthPermissionsRequested: healthPermissionsRequested,
            isSyncing: syncPresentationIsActive,
            statusIsError: statusIsError,
            pendingOutboxCount: pendingOutboxCount,
            hasCommittedMailboxConnection: receiverSettingsSaved && committedMailboxBindingID != nil
        )
    }

    var setupState: CompanionSetupState {
        CompanionSetupState.evaluate(setupSnapshot)
    }

    var syncPresentationIsActive: Bool {
        isSyncing || automaticSyncOwnerIsActive
    }

    var syncPresentation: CompanionSyncPresentation {
        CompanionSyncPresentation(
            snapshot: setupSnapshot,
            canSendConnectionTest: canSyncHealthData,
            isPairing: isPairing,
            hasPendingPairing: hasPendingPairing,
            hasPendingPrivateStorageRecovery: hasPendingPrivateStorageRecovery,
            usesMailboxTransport: usesMailboxTransport,
            backgroundSyncEnabled: backgroundSyncEnabled,
            hasPublishedMailboxItem: hasPublishedMailboxItem,
            inFlightCount: inFlightCount,
            isSettlingBackgroundUploads: backgroundActivity.settling && acceptedFinalizationHold == nil
        )
    }

    var activityMailboxFailureMessage: String? {
        guard usesMailboxTransport, let diagnostic = mailboxDeliveryDiagnosticLines.last,
              diagnostic.failureGeneration == settingsStore.receiverSettingsGenerationToken else { return nil }
        return diagnostic.message
    }

    var activityStatusDetail: String {
        let presentation = syncPresentation
        switch presentation.phase {
        case .needsAttention:
            return displayStatusMessage
        case .mailboxQueued, .mailboxConfirmationWaiting:
            return activityMailboxFailureMessage ?? presentation.detail
        default:
            return presentation.detail
        }
    }

    var lastAcceptedTransferObservation: LastAcceptedTransferObservation? {
        guard receiverSettingsSaved, let bindingID = settingsStore.receiverBindingID else { return nil }
        return acceptedTransferStore.load(
            bindingID: bindingID,
            generation: settingsStore.receiverSettingsGenerationToken
        )
    }

    private func recordAcceptedTransfer(
        bindingID: String,
        generation: String,
        evidenceKind: LastAcceptedTransferObservation.EvidenceKind
    ) {
        guard settingsStore.receiverBindingID == bindingID,
              settingsStore.receiverSettingsGenerationToken == generation else { return }
        acceptedTransferStore.record(LastAcceptedTransferObservation(
            bindingID: bindingID,
            generation: generation,
            observedAt: Date(),
            evidenceKind: evidenceKind
        ))
    }

    var setupStateDetail: String {
        switch setupState {
        case .unpaired:
            return "Connect this iPhone before syncing Apple Health data."
        case .pairedNeedsHealthPermission:
            return "Open Apple Health and allow the data you want to sync."
        case .ready:
            return "Use Sync Now when you want to update your data."
        case .syncing:
            return "Sync is running. Keep the connection reachable until it finishes."
        case .degraded:
            return "Something needs attention. Run Sync Now again, then open Details if it still fails."
        }
    }

    var canRunPrimaryAction: Bool {
        guard terminalPayloadActionAdmissionIsOpen, canSyncHealthData else { return false }
        switch setupState {
        case .unpaired, .syncing:
            return false
        case .pairedNeedsHealthPermission, .ready, .degraded:
            return true
        }
    }

    var statusLaneSummaries: [CompanionStatusLane] {
        CompanionStatusLaneBuilder.lanes(
            snapshot: setupSnapshot,
            backgroundSyncEnabled: backgroundSyncEnabled
        )
    }

    var automaticSyncScopeSummary: String {
        "All supported Apple Health data you allow. iOS decides background timing."
    }

    var healthPermissionScopeSummary: String {
        #if canImport(HealthKit)
        let runtimeAvailableTypeCount = HealthKitReadTypeCatalog.availableTypeCodes(
            forTypeCodes: HealthBridgeBackgroundSync.supportedUnifiedReadTypeCodes
        ).count
        return "Requests read-only access to all \(runtimeAvailableTypeCount) supported types currently available on this iPhone; Apple Health still lets you deny each item."
        #else
        return "Apple Health read access is unavailable on this platform."
        #endif
    }

    var automaticSyncCoverageDetail: String {
        #if canImport(HealthKit)
        let runtimeAvailableQuantityTypeCount = HealthKitReadTypeCatalog.availableTypeCodes(
            forTypeCodes: enabledBroadQuantityTypeCodes
        ).count
        let activeObserverQueryCount = automaticSyncActiveObserverCount
        let backgroundDeliveryEnabledCount = backgroundDeliveryRegistrationResults.values.filter { $0 }.count
        let backgroundDeliveryFailureCount = backgroundDeliveryRegistrationResults.values.filter { !$0 }.count
        #else
        let runtimeAvailableQuantityTypeCount = 0
        let activeObserverQueryCount = 0
        let backgroundDeliveryEnabledCount = 0
        let backgroundDeliveryFailureCount = 0
        #endif
        return CompanionAutomaticSyncCoveragePresentation.detail(
            runtimeAvailableQuantityTypeCount: runtimeAvailableQuantityTypeCount,
            activeObserverQueryCount: activeObserverQueryCount,
            backgroundDeliveryEnabledCount: backgroundDeliveryEnabledCount,
            backgroundDeliveryFailureCount: backgroundDeliveryFailureCount
        )
    }

    var healthHistoryDepthRows: [HealthHistoryDepthOptionRow] {
        HealthHistoryDepthPresentation.optionRows(selected: healthHistoryDepth)
    }

    var healthHistoryDepthOptionID: String {
        HealthHistoryDepthPresentation.optionID(for: healthHistoryDepth)
    }

    var healthHistoryDepthSummary: String {
        HealthHistoryDepthPresentation.summary(selected: healthHistoryDepth)
    }

    var historicalBackfillSummary: String {
        HealthHistoricalBackfillPresentation.summary(state: historicalBackfillState)
    }

    var canChangeHealthHistoryDepth: Bool {
        terminalUserActionAdmissionIsOpen
    }

    func setHealthHistoryDepthOption(_ optionID: String) {
        guard canChangeHealthHistoryDepth else { return }
        let selected = HealthHistoryDepthPresentation.historyDepth(forOptionID: optionID)
        if selected != healthHistoryDepth { invalidateActivityDiagnostics() }
        healthHistoryDepthStore.saveHistoryDepth(selected)
        healthHistoryDepth = healthHistoryDepthStore.historyDepth
        statusIsError = false
        statusMessage = "Saved Apple Health history window: \(HealthHistoryDepthPresentation.summary(selected: healthHistoryDepth))"
    }

    func saveReceiverSettings() async {
        guard terminalUserActionAdmissionIsOpen else { return }
        defer { activateAutomaticSyncIfReady() }
        do {
            try await withTerminalTransitionRequestGate { [self] in
                pairingRequestEpoch.invalidate()
                let previousGeneration = settingsStore.receiverSettingsGenerationToken
                let newReceiverURLString = receiverURLString
                let previousBindingID = settingsStore.receiverBindingID
                let newBearerToken = bearerToken
                guard try !settingsStore.receiverSettingsAreCleared() else {
                    statusIsError = true
                    statusMessage = describe(ReceiverPairingStateError.enrollmentRequired)
                    return
                }
                let transition: (
                    result: Void,
                    committedGeneration: String,
                    postCommitRecoveryRequired: Bool
                )
                do {
                    transition = try await performTerminalConnectionTransitionWhileHoldingRequestGate(
                        cancelPairingOperation: true
                    ) { expectedGeneration in
                        guard let outbox = self.outbox else { throw ReceiverPairingStateError.outboxUnavailable }
                        if try outbox.hasIssuedObservation(),
                           try self.settingsStore.loadBearerToken() != newBearerToken
                            || self.settingsStore.receiverURLString != newReceiverURLString {
                            throw ReceiverPairingStateError.orderedSource
                        }
                        try self.settingsStore.saveImportedCredential(
                            receiverURLString: newReceiverURLString,
                            bearerToken: newBearerToken,
                            expectedGeneration: expectedGeneration
                        )
                    }
                } catch {
                    statusIsError = true
                    statusMessage = "Saving connection settings failed: \(describe(error))"
                    return
                }

                do {
                    try requireCommittedConnectionGenerationWhileHoldingRequestGate(
                        transition.committedGeneration
                    )
                    receiverSettingsSaved = Self.receiverSettingsAreComplete(
                        urlString: settingsStore.receiverURLString,
                        bearerToken: try settingsStore.loadBearerToken()
                    ) && settingsStore.receiverBindingID != nil && outboxIdentityMigrationReady
                    if settingsStore.receiverSettingsGenerationToken != previousGeneration {
                        reschedulePendingBackgroundOutboxUploadsAfterReceiverChange()
                    }
                    if transition.postCommitRecoveryRequired || !outboxIdentityMigrationReady {
                        statusIsError = true
                        statusMessage = "Connection saved, but private sync storage must recover before uploads can resume."
                    } else {
                        if receiverSettingsSaved, settingsStore.receiverBindingID != previousBindingID {
                            setupLinkReplacementFailure = nil
                        }
                        statusIsError = false
                        statusMessage = settingsStore.healthUploadBindingID == nil
                            ? describe(ReceiverPairingStateError.enrollmentRequired)
                            : "Saved connection on this iPhone."
                    }
                } catch {
                    reloadCommittedReceiverSettings()
                    statusIsError = true
                    statusMessage = "Connection change was saved, but secure local verification failed. Reopen Settings before syncing."
                }
            }
        } catch {
            statusIsError = true
            statusMessage = "Saving connection settings was cancelled before it could start."
        }
    }

    func disconnectReceiver() async -> DisconnectReceiverOutcome {
        #if os(iOS)
        let finishSettlement = backgroundUploader.beginDisconnectSettlement()
        defer { finishSettlement() }
        #endif
        guard terminalUserActionAdmissionIsOpen else {
            return .rejected(
                message: "Another connection change is already in progress. Your saved server connection was not changed.",
                pendingOutboxCount: trustedPendingOutboxCount(),
                connectionPreserved: receiverSettingsSaved
            )
        }
        // Preflight can reject a queued file without ever stopping automatic
        // sync. Activating it here would start a new catch-up on that file.
        var enteredTransition = false
        defer { if enteredTransition { activateAutomaticSyncIfReady() } }
        do {
            return try await withTerminalTransitionRequestGate { [self] in
                await self.performDisconnectReceiverWhileHoldingRequestGate(enteredTransition: &enteredTransition)
            }
        } catch {
            return .rejected(
                message: "The disconnect request was cancelled before it could start. Your saved server connection was not changed.",
                pendingOutboxCount: trustedPendingOutboxCount(),
                connectionPreserved: receiverSettingsSaved
            )
        }
    }

    private func performDisconnectReceiverWhileHoldingRequestGate(enteredTransition: inout Bool) async -> DisconnectReceiverOutcome {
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

    private func checkReceiverHealth() async -> ConnectionProbeResult {
        if settingsStore.activeTransport == .mailbox {
            do {
                try makeProductionMailboxDelivery().validateAvailability()
                return .reachable("Mailbox folder is ready on this iPhone. Receiver delivery has not been verified.")
            } catch {
                return .failed(
                    "Encrypted iCloud mailbox check failed: \(describe(error))", issue: .mailboxUnavailable
                )
            }
        }
        guard let url = URL(string: receiverURLString) else {
            return .failed("Bridge URL is invalid.", issue: .invalidAddress)
        }

        do {
            _ = try await receiverClient.healthCheck(forBatchURL: url)
            return .reachable("Receiver is reachable. Uploads have not been verified.")
        } catch {
            let issue: ConnectionIssue? = switch (error as? URLError)?.code {
            case .cannotParseResponse: .invalidAddress
            case .notConnectedToInternet: .offline
            case .cannotFindHost, .cannotConnectToHost, .timedOut, .networkConnectionLost:
                .unreachable
            case .secureConnectionFailed, .serverCertificateUntrusted,
                 .serverCertificateHasBadDate, .serverCertificateHasUnknownRoot,
                 .serverCertificateNotYetValid:
                .secureConnection
            default: nil
            }
            return .failed("Local bridge check failed: \(describe(error))", issue: issue)
        }
    }

    private var hasCapabilityBudget: Bool {
        #if os(iOS)
        let state = directApplicationState()
        return (!requiresHandoff && state.active) || state.remaining > ReceiverClient.healthCheckTimeout + 1
        #else
        return true
        #endif
    }

    private func refreshNutritionSupport() async throws -> NutritionSupport {
        let capabilities = try await ReceiverCapabilityResolver.resolve(
            settingsStore: settingsStore, client: receiverClient,
            readMailbox: { identity in
                try await self.makeProductionMailboxDelivery().readReceiverCapabilities(identity: identity)
            },
            validate: {
                try Task.checkCancellation()
                guard self.terminalPayloadActionAdmissionIsOpen, self.canContinueManualDirect else { throw CancellationError() }
                try self.outbox?.requireUploadAdmission()
            }
        )
        let support = NutritionSupport(capabilities: capabilities)
        nutritionNotice = support.notice
        return support
    }

    func checkConnection() async {
        guard terminalPayloadActionAdmissionIsOpen else { return }
        let taskID = UUID()
        let task = automaticSyncDiagnosticStore.trackedTask { [weak self] in
            guard let self else { return }
            await self.performCheckConnection()
        }
        trackedSyncTasks[taskID] = task
        await task.value
        trackedSyncTasks.removeValue(forKey: taskID)
    }

    func cancelCurrentForegroundAction() async {
        let activeTasks = Array(trackedSyncTasks.values)
        guard !activeTasks.isEmpty else { return }
        activeTasks.forEach { $0.cancel() }
        for task in activeTasks {
            await task.value
        }
        isSyncing = false
        isCheckingConnection = false
        statusIsError = false
        statusMessage = "Cancelled. Any already queued uploads remain available for retry."
    }

    private func performCheckConnection() async {
        guard !isCheckingConnection else { return }
        guard canSendConnectionTest, !Task.isCancelled else { return }
        let generation = settingsStore.receiverSettingsGenerationToken
        isCheckingConnection = true
        pairingInputError = nil
        defer {
            if !taskUIPublicationIsSuppressed {
                isCheckingConnection = false
            }
        }

        let result = await checkReceiverHealth()
        guard !Task.isCancelled, !taskUIPublicationIsSuppressed,
              generation == settingsStore.receiverSettingsGenerationToken else { return }
        switch result {
        case .reachable(let message):
            lastConnectionCheck = ConnectionCheckNotice(
                message: message, isError: false, generation: generation
            )
        case .failed(let message, let issue):
            lastConnectionCheck = ConnectionCheckNotice(
                message: issue?.message ?? CompanionPrimaryStatusMessage.sanitized(from: message, isError: true),
                isError: true, generation: generation
            )
        }
    }

    func performPrimaryAction() async {
        guard terminalPayloadActionAdmissionIsOpen else { return }
        switch setupState {
        case .unpaired:
            statusIsError = false
            statusMessage = "Connect this iPhone first using the setup link or manual settings."
        case .pairedNeedsHealthPermission:
            await requestHealthPermissions()
        case .ready, .degraded:
            await syncAllNow()
        case .syncing:
            break
        }
    }

    func syncAllNow() async {
        guard terminalPayloadActionAdmissionIsOpen else { return }
        guard let automaticSyncRuntime else {
            statusIsError = true
            statusMessage = "Sync is unavailable until application startup finishes."
            return
        }
        let taskID = UUID()
        let task = automaticSyncDiagnosticStore.trackedTask {
            await automaticSyncRuntime.runManualSync()
        }
        trackedSyncTasks[taskID] = task
        await task.value
        trackedSyncTasks.removeValue(forKey: taskID)
        if !bootstrapCompleted {
            await bootstrap()
        }
    }

    @discardableResult
    func performManualSyncOpportunity(
        processPendingTypes: @escaping AutomaticSyncEngine.ProcessPendingTypes
    ) async -> Bool {
        guard !Task.isCancelled else { return false }
        defer {
            if !usesMailboxTransport { schedulePendingBackgroundOutboxUploadsIfAllowed() }
        }
        return await manualSyncProcessor.run(processPendingTypes: processPendingTypes)
    }

    private func runWithExclusiveDirectOutboxTransfer<Result>(
        reschedulePendingUploads: Bool = true,
        retainBackgroundHead: (@MainActor () async throws -> Bool)? = nil,
        _ operation: @escaping @MainActor () async throws -> Result
    ) async throws -> Result {
        directOutboxTransferRequestCount += 1
        do {
            try await directOutboxTransferGate.acquire()
        } catch {
            directOutboxTransferRequestCount -= 1
            if reschedulePendingUploads, directOutboxTransferRequestCount == 0 {
                schedulePendingBackgroundOutboxUploadsIfAllowed()
            }
            throw error
        }
        do {
            #if os(iOS)
            await cancelBackgroundOutboxSchedulingIfNeeded()
            backgroundUploader.exclusiveTransfer = true
            let retained: Bool
            if let retainBackgroundHead {
                retained = try await retainBackgroundHead()
            } else {
                // Manual FIFO users cannot skip a live head. Leave the lease
                // alone and retry after its callback, even on a cold launch.
                if terminalPayloadActionAdmissionIsOpen {
                    let barrier = BackgroundURLSessionOutboxUploader.CollectionBarrier()
                    defer { barrier.release() }
                    guard try await retainCurrentUploads(through: barrier).isEmpty else {
                        throw CancellationError()
                    }
                }
                retained = false
            }
            if !retained, let platformBackgroundPayloadDrain {
                guard await platformBackgroundPayloadDrain() else {
                    throw CancellationError()
                }
            } else if !retained {
                let cancellationResult = await backgroundUploader.cancelPendingUploads()
                let legacyCancellationResult = await BackgroundURLSessionOutboxUploader.shared
                    .cancelInheritedLegacyUploads()
                let hasPendingUploadTasks = await backgroundUploader.hasPendingUploadTasks()
                guard BackgroundUploadCancellationPolicy.canBeginDirectTransfer(
                    cancellationWasFullyFinalized: cancellationResult.fullyFinalized
                        && legacyCancellationResult.fullyFinalized,
                    hasPendingUploadTasks: hasPendingUploadTasks
                ) else {
                    throw CancellationError()
                }
            }
            #endif
            let result = try await operation()
            await finishExclusiveDirectOutboxTransfer(reschedulePendingUploads: reschedulePendingUploads)
            return result
        } catch {
            await finishExclusiveDirectOutboxTransfer(reschedulePendingUploads: reschedulePendingUploads)
            throw error
        }
    }

    private func finishExclusiveDirectOutboxTransfer(reschedulePendingUploads: Bool) async {
        #if os(iOS)
        backgroundUploader.exclusiveTransfer = false
        #endif
        await directOutboxTransferGate.release()
        directOutboxTransferRequestCount -= 1
        if reschedulePendingUploads, directOutboxTransferRequestCount == 0 {
            schedulePendingBackgroundOutboxUploadsIfAllowed()
        }
    }

    #if os(iOS)
    private func retainCurrentUploads(
        through barrier: BackgroundURLSessionOutboxUploader.CollectionBarrier
    ) async throws -> Set<String> {
        guard backgroundSyncEnabled else { return [] }
        let scope = try settingsStore.directUploadSnapshot()
        guard let outbox else { throw CompanionPrivateStorageError.outboxUnavailable }
        let preference = backgroundSyncPreferenceGeneration
        return try await backgroundUploader.retainCollectingUploads(
            outbox: outbox, receiverGeneration: scope?.generation,
            receiverBindingID: scope?.binding, barrier: barrier,
            isCurrent: {
                self.outbox === outbox && self.backgroundSyncEnabled && self.terminalPayloadActionAdmissionIsOpen
                    && self.backgroundSyncPreferenceGeneration == preference
            }
        ) ?? []
    }
    #endif

    private func flushAutomaticPendingOutbox(reschedulePendingUploads: Bool = true) async throws -> Bool {
        guard settingsStore.activeTransport == .directHTTP else {
            return await flushPendingOutbox(executionMode: .automatic)
        }
        if manualDirectPrepass { return await flushPendingOutbox(executionMode: .automatic) }
        guard !requiresHandoff else { return false }
        #if os(iOS)
        let barrier = BackgroundURLSessionOutboxUploader.CollectionBarrier()
        defer { retainedOwners.removeAll(); barrier.release() }
        #endif
        return try await runWithExclusiveDirectOutboxTransfer(
            reschedulePendingUploads: reschedulePendingUploads,
            retainBackgroundHead: {
                #if os(iOS)
                self.retainedOwners = try await self.retainCurrentUploads(through: barrier)
                return !self.retainedOwners.isEmpty
                #else
                return false
                #endif
            }
        ) {
            guard !self.requiresHandoff else { return false }
            return await self.flushPendingOutbox(executionMode: .automatic)
        }
    }

    private func collectAutomaticDirectTypes(
        _ processPendingTypes: @escaping AutomaticSyncEngine.ProcessPendingTypes,
        reentryTypes: Set<String>?,
        acknowledgedRawStepsGeneration: Int?
    ) async throws -> (
        processing: Result<Bool, Error>,
        deferredTypes: Set<String>,
        enqueuedPayloads: Bool,
        handedOff: Bool,
        rawStepsGeneration: Int?
    ) {
        var handedOff = false
        #if os(iOS)
        let barrier = BackgroundURLSessionOutboxUploader.CollectionBarrier()
        defer {
            retainedOwners.removeAll()
            barrier.release()
        }
        #endif
        return try await runWithExclusiveDirectOutboxTransfer(
            reschedulePendingUploads: false,
            retainBackgroundHead: {
                #if os(iOS)
                self.retainedOwners = try await self.retainCurrentUploads(through: barrier)
                handedOff = !self.retainedOwners.isEmpty
                #endif
                return handedOff
            }
        ) { [self] in
            try await self.preparePrivateStorageForUploadAdmission()
            let target = try self.capturePayloadDeliveryTarget()
            guard let outbox = self.outbox else {
                throw CompanionPrivateStorageError.outboxUnavailable
            }
            let items = try outbox.pendingItems()
            // Unknown payload types cannot establish that a HealthKit lane is independent.
            // Fail before collection rather than reading against an unknown retained cursor.
            let pendingTypes = try await SleepSyncValueWork.run {
                Set(try items.flatMap { item -> [String] in
                    let batch = try JSONDecoder().decode(
                        HealthBridgeBatchV1.self, from: Data(contentsOf: item.fileURL)
                    )
                    // Catalogue-only probes do not own any HealthKit read progress.
                    guard !batch.samples.isEmpty || !batch.workouts.isEmpty
                            || !batch.sleepSessions.isEmpty || !batch.deletedRecords.isEmpty
                            || batch.sync.cursors.contains(where: { $0.cursorKind != "connection_test" })
                    else { return [] }
                    return GenericQuantityCoveragePolicy.canonicalTypeCodes(
                        for: batch.healthTypes.map(\.typeCode)
                    )
                })
            }
            try self.requireCurrentPayloadDeliveryTarget(target)
            guard self.outbox === outbox, try outbox.pendingItems() == items else {
                throw CancellationError()
            }
            // A staged sequence owns its lanes even though it has no leasable file.
            let stagedTypes = try outbox.stagedDirectTypes(for: target.bindingID)
            self.directPacker = DirectBatchPacker(generation: target.generation)
            self.automaticDirectPendingTypes = pendingTypes.union(stagedTypes ?? Set(self.automaticSyncSelectedEligibleTypeCodes()))
            self.automaticDirectReentryTypes = reentryTypes
            self.automaticDirectDeferredTypes = []
            self.automaticDirectRawStepsGeneration = acknowledgedRawStepsGeneration
            defer {
                self.directPacker = nil
                self.collectingGenerations = [:]
                self.automaticDirectPendingTypes = nil
                self.automaticDirectReentryTypes = nil
                self.automaticDirectDeferredTypes = []
                self.automaticDirectRawStepsGeneration = nil
            }
            #if os(iOS)
            defer {
                self.automaticDirectHandoff = nil
                self.drainForegroundPack = nil
                self.transitionHandoff = nil
            }
            let preference = self.backgroundSyncPreferenceGeneration
            var sealFailure: Error?
            self.drainForegroundPack = { [weak self] in
                if let sealFailure { throw sealFailure }
                guard let self, let owner = self.automaticDirectOwner,
                      self.trackedSyncTasks[owner]?.isCancelled == false, self.backgroundSyncEnabled,
                      self.backgroundSyncPreferenceGeneration == preference,
                      self.outbox === outbox, self.terminalPayloadActionAdmissionIsOpen else { throw CancellationError() }
                try self.requireCurrentPayloadDeliveryTarget(target)
                do {
                    try self.sealStagedQuantities(into: outbox, target: target)
                } catch {
                    // A rename may have committed any prefix. Never replay
                    // the pack in memory, even if the engine returns blocked.
                    sealFailure = error
                    throw error
                }
            }
            var lastAttempt: Int?
            self.automaticDirectHandoff = { [weak self] in
                guard let self, self.requiresHandoff, !Task.isCancelled else { return handedOff }
                if self.directPacker?.files.isEmpty == false {
                    do { try self.drainForegroundPack?() } catch {
                        if let owner = self.automaticDirectOwner { self.trackedSyncTasks[owner]?.cancel() }
                        return handedOff
                    }
                }
                guard lastAttempt != self.sealedSequences,
                      self.sealedSequences > 0 || !items.isEmpty else { return handedOff }
                lastAttempt = self.sealedSequences
                let publication = await self.publishAutomaticDirectUploads(outbox, to: target, barrier: barrier)
                self.retainedOwners.formUnion(publication.resumed)
                handedOff = !self.retainedOwners.isEmpty
                self.refreshPendingOutboxCount()
                return handedOff
            }
            if !items.isEmpty { _ = await self.automaticDirectHandoff?() }
            #endif
            let processing: Result<Bool, Error>
            do {
                try self.requireCurrentPayloadDeliveryTarget(target)
                let processed = try await processPendingTypes()
                // Reads are still dirty until a file and its whole ledger are
                // durable. A cancelled owner must never publish after reset.
                try self.requireCurrentPayloadDeliveryTarget(target)
                guard self.outbox === outbox else { throw CancellationError() }
                #if os(iOS)
                try self.drainForegroundPack?()
                #else
                try self.sealStagedQuantities(into: outbox, target: target)
                #endif
                #if os(iOS)
                _ = await self.automaticDirectHandoff?()
                #endif
                if !self.requiresHandoff { self.refreshPendingOutboxCount() }
                if handedOff, !self.requiresHandoff, reentryTypes == nil {
                    // URLSession owns delivery and cannot resume HealthKit collection.
                    // Check receiver support once independent reads are safely queued.
                    // Same-lane progress still has to wait for its FIFO acknowledgment.
                    let independent = self.automaticDirectDeferredTypes
                        .subtracting(pendingTypes).filter(NutritionCompatibility.isNutrition)
                    if !independent.isEmpty {
                        try self.requireCurrentPayloadDeliveryTarget(target)
                        self.automaticDirectReentryTypes = independent
                        _ = try await processPendingTypes()
                    }
                }
                processing = .success(processed)
            } catch {
                processing = .failure(error)
            }
            #if os(iOS)
            _ = await self.transitionHandoff?.value
            self.automaticDirectHandoff = nil
            self.drainForegroundPack = nil
            if case .success = processing, !self.retainedOwners.isEmpty, !self.requiresHandoff {
                // Existing owners remain leased through the barrier. Send only
                // disjoint files, without cancelling the unresolved transfers.
                _ = await self.flushPendingOutbox(executionMode: .automatic)
            }
            #endif
            // Account for durable work inside the gate even if a later lane throws.
            let previousIDs = Set(items.map(\.id))
            let enqueuedPayloads = Result {
                try outbox.pendingItems().contains { !previousIDs.contains($0.id) }
            }
            return (
                processing.flatMap { processed in enqueuedPayloads.map { _ in processed } },
                self.automaticDirectDeferredTypes,
                (try? enqueuedPayloads.get()) == true,
                handedOff,
                self.automaticDirectRawStepsGeneration
            )
        }
    }

    #if os(iOS)
    private func publishAutomaticDirectUploads(
        _ outbox: FileOutbox,
        to target: PayloadDeliveryTarget,
        barrier: BackgroundURLSessionOutboxUploader.CollectionBarrier
    ) async -> DirectUploadPublication {
        guard case .directHTTP(let url) = target.route,
              let scope = try? settingsStore.directUploadSnapshot(),
              scope.binding == target.bindingID, scope.generation == target.generation,
              scope.direct.receiverURLString == url.absoluteString else { return DirectUploadPublication() }
        let allowed = { @MainActor in
            guard let owner = self.automaticDirectOwner, self.trackedSyncTasks[owner]?.isCancelled == false else { return false }
            return self.directOutboxTransferRequestCount == 1
                && self.automaticDirectPendingTypes != nil
                && self.localAutomaticSyncPrerequisitesReady && !self.hasPendingPairing && self.terminalPayloadActionAdmissionIsOpen
                && self.backgroundSyncRequestedEnabled && self.backgroundSyncEnabled
                && self.missingObservationOrder == nil && self.outbox === outbox
                && URL(string: self.receiverURLString) == url
                && self.connectionTerminalBarrier.allowsPostResponseMutation(
                    capturedGeneration: target.generation, currentGeneration: scope.generation)
        }
        guard allowed() else { return DirectUploadPublication() }
        do {
            if let scheduleDirectBackgroundUploads {
                let publication = try await scheduleDirectBackgroundUploads()
                if allowed(), (try? settingsStore.directUploadSnapshot()) == scope {
                    outbox.noteDirectHandoff(publication.resumed, generation: scope.generation)
                }
                return publication
            }
            return try await backgroundUploader.schedulePendingUploads(
                outbox: outbox, receiverURL: url, bearerToken: scope.direct.bearerToken,
                receiverGeneration: target.generation, receiverBindingID: target.bindingID,
                collectionBarrier: barrier, isUploadAllowed: allowed
            )
        } catch {
            // Preflight failed. Earlier leases stay protected through the barrier.
            return DirectUploadPublication()
        }
    }
    #endif

    private func deferAutomaticDirectTypes(_ generations: [String: Int]) -> AutomaticSyncTypeResult {
        automaticDirectDeferredTypes.formUnion(generations.keys)
        return .deferredCovering(generations)
    }

    private func flushPendingOutbox(executionMode: HealthBridgeSyncExecutionMode) async -> Bool {
        guard !hasPendingPairing, !Task.isCancelled else {
            statusIsError = true
            statusMessage = "Queued upload retry is paused while pairing recovery is in progress."
            return false
        }
        do {
            try await preparePrivateStorageForUploadAdmission()
        } catch is CancellationError {
            return false
        } catch {
            refreshPendingOutboxCount()
            statusIsError = true
            statusMessage = "Queued upload retry is blocked until private storage is recovered: \(describe(error))"
            return false
        }
        guard let outbox else {
            refreshPendingOutboxCount()
            statusIsError = true
            statusMessage = CompanionPrivateStorageError.outboxUnavailable.localizedDescription
            return false
        }
        guard let target = try? capturePayloadDeliveryTarget() else {
            statusIsError = true
            statusMessage = "Bridge URL is invalid."
            return false
        }

        do {
            try requireCurrentPayloadDeliveryTarget(target)
            let upload = try await uploadPendingOutbox(
                outbox,
                to: target,
                executionMode: executionMode
            )
            let summary = upload.summary
            try requireCurrentPayloadDeliveryTarget(target)
            refreshPendingOutboxCount()
            if target.route == .mailbox,
               summary.failedCount == 0 {
                // The published FIFO head still needs its ACK. A staged tail has no envelope yet.
                if outbox.hasStagedSizeHold && !hasPublishedMailboxItem {
                    throw BatchSizeError.oversizedPendingUpload
                }
                statusIsError = false
                statusMessage = "Secure mailbox delivery confirmed \(summary.uploadedCount) item(s). Waiting for receiver confirmation: \(inFlightCount)."
            } else if summary.failedCount > 0 {
                statusIsError = true
                statusMessage = "Some queued uploads did not finish: attempted \(summary.attemptedCount), uploaded \(summary.uploadedCount), failed \(summary.failedCount). \(Self.firstFailureSentence(summary)) Queued uploads: \(pendingOutboxCount)."
                if executionMode == .foreground, target.route != .mailbox { return false }
            } else {
                statusIsError = false
                if summary.uploadedCount > 0 {
                    statusMessage = "Queued uploads sent: \(summary.uploadedCount). Remaining: \(pendingOutboxCount)."
                } else if pendingOutboxCount > 0 {
                    statusMessage = "Nothing was sent. Queued uploads remaining: \(pendingOutboxCount)."
                }
            }
            return true
        } catch let conflict as RejectedSleepBaselineOutboxItem {
            do {
                try await recoverRejectedSleepBaseline(conflict)
                if outbox.automaticSyncDiagnosticDraft?.firstOperationalFailure?.stage == .transport {
                    statusIsError = true
                    statusMessage = "Sleep recovery finished. An earlier queued upload still needs a retry."
                    return false
                }
                statusIsError = false
                statusMessage = "Receiver rejected an older Sleep reset epoch. The rejected FIFO item was retired durably; a newer authoritative baseline will be generated."
                return true
            } catch is CancellationError {
                return false
            } catch {
                refreshPendingOutboxCount()
                statusIsError = true
                statusMessage = "Queued Sleep epoch recovery failed: \(describe(error))"
                return false
            }
        } catch {
            // A target change can stop the drain without cancelling the Task.
            if executionMode == .automatic, error is CancellationError {
                outbox.automaticSyncDiagnosticDraft?.noteFailure(.classified(stage: .unknown, isCancellation: true))
            }
            refreshPendingOutboxCount()
            statusIsError = true
            statusMessage = "Queued upload retry failed: \(describe(error))"
            return false
        }
    }

    func clearPendingOutbox() async {
        // Starting a retained reset without evidence would leave a reset
        // marker blocking the only safe recovery, explicit disconnect.
        if let missingObservationOrder {
            statusIsError = true
            statusMessage = missingObservationOrder.localizedDescription
            return
        }
        guard !terminalRecoveryRequestIsActive else {
            statusIsError = true
            statusMessage = "Private sync-state reset is already in progress."
            return
        }
        terminalRecoveryRequestIsActive = true
        let resumeDiagnostics = automaticSyncDiagnosticStore.suspendRecording()
        invalidateActivityDiagnostics()
        defer {
            invalidateActivityDiagnostics()
            resumeDiagnostics()
            terminalRecoveryRequestIsActive = false
            activateAutomaticSyncIfReady()
        }
        pairingRequestEpoch.invalidate()
        bootstrapRetryGeneration &+= 1
        let bootstrapTaskToCancel = bootstrapTask
        let pairingTaskToCancel = pairingTask
        bootstrapTaskToCancel?.cancel()
        pairingTaskToCancel?.cancel()
        await pairingTaskToCancel?.value
        await bootstrapTaskToCancel?.value
        guard terminalRequestLifecycleSnapshot.admitsUserAction else {
            statusIsError = true
            statusMessage = "Private sync-state reset could not start because another connection change is still finishing. Try Reset Private Sync State again."
            return
        }
        let needsBootstrap: Bool
        do {
            needsBootstrap = try await withTerminalTransitionRequestGate { [self] in
                pairingRequestEpoch.invalidate()
                return await self.performClearPendingOutboxWhileHoldingRequestGate()
            }
        } catch {
            statusIsError = true
            statusMessage = "Private sync-state reset was cancelled before it could start."
            return
        }
        if needsBootstrap {
            terminalRecoveryRequestIsActive = false
            await retryBootstrapAfterRecoveryIfNeeded()
        }
    }

    private func performClearPendingOutboxWhileHoldingRequestGate() async -> Bool {
        let expectedConnectionGeneration = settingsStore.receiverSettingsGenerationToken
        let cleared: Bool
        do {
            cleared = try await connectionTerminalBarrier.performRecovery(
                closeAdmission: {
                    self.privateStorageAdmissionReady = false
                    self.automaticSyncRuntime?.stopAdmission()
                },
                prepareRecovery: {
                    try self.requireUnchangedConnectionGenerationDuringRecovery(
                        expectedConnectionGeneration
                    )
                    guard let outboxDirectoryURL = self.outboxDirectoryURL else {
                        throw CompanionPrivateStorageError.outboxUnavailable
                    }
                    try FileOutbox.beginTerminalResetRequest(
                        directory: outboxDirectoryURL
                    )
                    self.refreshPendingOutboxCount()
                },
                cancelAndAwaitPairing: {
                    await self.cancelPairingOperationIfNeeded()
                },
                cancelAndAwaitForegroundPayloads: {
                    await self.cancelAndAwaitForegroundPayloadTasks()
                },
                drainBackgroundPayloads: {
                    await self.drainTerminalBackgroundPayloadCancellation()
                },
                commit: {
                    try await self.runWithExclusiveDirectOutboxTransfer {
                        do {
                            do {
                                try self.retryPrivateStoreInitialization()
                            } catch {
                                self.outbox = nil
                            }
                            try self.requireUnchangedConnectionGenerationDuringRecovery(
                                expectedConnectionGeneration
                            )
                            self.refreshPendingOutboxCount()
                        } catch {
                            self.refreshPendingOutboxCount()
                            self.statusIsError = true
                            self.statusMessage = "Starting queued-upload deletion failed: \(self.describe(error))"
                            return false
                        }
                        return await self.performClearPendingOutbox()
                    }
                }
            )
        } catch ReceiverConnectionTerminalBarrierError.backgroundPayloadCancellationNotFinalized {
            refreshPendingOutboxCount()
            statusIsError = true
            statusMessage = "Private sync-state reset is prepared, but iOS is still finalizing a background transfer. Close and reopen the app to finish the reset safely."
            backgroundSyncStatus = "Background transfer cleanup is still finalizing; queued-upload deletion remains blocked until the app is reopened."
            return false
        } catch {
            statusIsError = true
            statusMessage = "Private sync-state reset failed: \(describe(error))"
            return false
        }
        guard cleared else { return false }
        if bootstrapCompleted {
            do {
                try await preparePrivateStorageForUploadAdmission()
            } catch {
                statusIsError = true
                statusMessage = "Private storage recovery failed: \(describe(error))"
            }
            return false
        }
        return true
    }

    private func resetPrivateSyncStateAndOutbox() throws -> FileOutboxDestructiveRecoveryResult {
        if connectionStateNeedsRecovery {
            try settingsStore.resetInvalidConnectionRecord()
            connectionStateNeedsRecovery = false
        } else {
            if settingsStore.activeTransport == .mailbox,
               mailboxKeyStore.diagnosticState() == .lost {
                try settingsStore.beginTerminalCancellationIntent(
                    expectedGeneration: settingsStore.receiverSettingsGenerationToken
                )
            }
            try settingsStore.resolveTerminalCancellationForPrivateReset()
        }
        guard let outboxDirectoryURL else {
            throw CompanionPrivateStorageError.outboxUnavailable
        }
        let owner = try settingsStore.ensureAtomicConnectionRecord().map(observationOwner)
        if let owner {
            try FileOutbox(directory: outboxDirectoryURL).prepareObservationReset(retaining: owner)
        }
        try pairingStateStore.resetPrivatePairingState()
        hasPendingPairing = false
        if sleepManifestStore == nil,
           let sleepManifestFileURL {
            sleepManifestStore = try FileSleepSyncManifestStore(
                fileURL: sleepManifestFileURL
            )
        }
        guard let sleepManifestStore else {
            throw CompanionPrivateStorageError.sleepManifestUnavailable
        }
        try sleepManifestStore.resetSynchronizationState()
        if cursorStateNeedsRecovery {
            guard let cursorStoreFileURL else {
                throw CompanionPrivateStorageError.cursorStoreUnavailable
            }
            cursorStore = try FileSyncCursorStore.replaceWithEmptyStore(
                fileURL: cursorStoreFileURL
            )
        } else if cursorStore == nil {
            guard let cursorStoreFileURL else {
                throw CompanionPrivateStorageError.cursorStoreUnavailable
            }
            cursorStore = try FileSyncCursorStore(fileURL: cursorStoreFileURL)
        }
        guard let cursorStore else {
            throw CompanionPrivateStorageError.cursorStoreUnavailable
        }
        try cursorStore.resetAll()
        try backgroundSyncStore.resetPendingObserverDirtiness()
        unconfirmedObserverRecovery = nil
        coreLaneUploadProofStore.resetAll()
        historicalBackfillStateStore.reset()
        refreshHistoricalBackfillPublishedStateIfAllowed()
        cursorStateNeedsRecovery = false
        try FileOutbox.beginDestructiveRecovery(directory: outboxDirectoryURL)
        try acceptedTransferStore.clear()
        let recovery = try FileOutbox.completeConfirmedTerminalReset(
            directory: outboxDirectoryURL, observationReset: owner.map { .retained($0) } ?? .unpaired
        )
        recovery.outbox.recoverySettingsStore = settingsStore
        setupLinkReplacementFailure = nil
        mailboxDeliveryDiagnosticLines = []
        return recovery
    }

    private func performClearPendingOutbox() async -> Bool {
        do {
            let recovery = try resetPrivateSyncStateAndOutbox()
            self.outbox = recovery.outbox
            let removedCount = recovery.removedPayloadCount
            outboxIdentityMigrationReady = true
            hasPendingPrivateStorageRecovery = false
            hasTransientPrivateStorageFailure = false
            reloadCommittedReceiverSettings()
            refreshPendingOutboxCount()
            statusIsError = false
            statusMessage = "Cleared \(removedCount) queued upload(s) and reset local sync progress. The next connected sync will rebuild receiver history."
            return true
        } catch {
            refreshPendingOutboxCount()
            statusIsError = true
            statusMessage = "Clearing queued uploads failed: \(describe(error))"
            return false
        }
    }

    func retryPrivateStorage() async {
        guard terminalUserActionAdmissionIsOpen else { return }
        bootstrapCompleted = false
        await bootstrap()
    }

    func retryPendingPairing() async {
        guard terminalUserActionAdmissionIsOpen, hasPendingPairing else { return }
        pairingFailurePresentation = nil
        bootstrapCompleted = false
        statusIsError = false
        statusMessage = "Retrying the pending pairing attempt..."
        await bootstrap()
    }

    func resetLostMailboxConnectionKey() async {
        guard canResetLostMailboxConnectionKey else {
            refreshMailboxKeyDiagnosticState()
            statusIsError = true
            statusMessage = "Mailbox connection key recovery was refused because the key is not provably lost or pairing, connection, queued-upload, or sync state is not safely idle."
            return
        }
        do {
            try await withTerminalTransitionRequestGate { [self] in
                let privateStorageAdmissionWasReady = privateStorageAdmissionReady
                beginTerminalTaskUIPublicationSuppression()
                do {
                    try await connectionTerminalBarrier.performRecovery(
                        closeAdmission: {
                            self.privateStorageAdmissionReady = false
                            self.automaticSyncRuntime?.stopAdmission()
                        },
                        cancelAndAwaitPairing: {
                            await self.cancelPairingOperationIfNeeded()
                        },
                        cancelAndAwaitForegroundPayloads: {
                            await self.cancelAndAwaitForegroundPayloadTasks()
                        },
                        drainBackgroundPayloads: {
                            await self.drainBackgroundPayloadCancellation()
                        },
                        commit: {
                            let pendingPairingExists =
                                (try? self.pairingCoordinator.hasPendingPairing()) ?? true
                            let terminalTransitionIsPending =
                                (try? self.pairingCoordinator
                                    .hasPendingCancellationRecovery()) ?? true
                            let authorization = MailboxKeyRecoveryAuthorization(
                                receiverActivationIsUnpaired:
                                    (try? self.settingsStore.receiverSettingsAreCleared())
                                    == true,
                                pendingPairingExists: pendingPairingExists,
                                terminalTransitionIsPending: terminalTransitionIsPending,
                                pendingOutboxCount: self.trustedPendingOutboxCount(),
                                operationIsActive: self.pairingTask != nil
                                    || self.foregroundCatchUpTask != nil
                                    || self.backgroundOutboxSchedulingTask != nil
                                    || !self.trackedSyncTasks.isEmpty
                                    || self.directOutboxTransferRequestCount != 0
                            )
                            try self.settingsStore.clearReceiverSettings(
                                expectedGeneration:
                                    self.settingsStore.receiverSettingsGenerationToken
                            )
                            try self.pairingStateStore.clearPending()
                            try self.mailboxKeyStore.resetLostKeyMaterial(
                                authorization: authorization
                            )
                        }
                    )
                } catch {
                    endTerminalTaskUIPublicationSuppression()
                    privateStorageAdmissionReady = privateStorageAdmissionWasReady
                    throw error
                }
                endTerminalTaskUIPublicationSuppression()
                privateStorageAdmissionReady = privateStorageAdmissionWasReady
                refreshMailboxKeyDiagnosticState()
            }
            statusIsError = false
            pairingFailurePresentation = nil
            statusMessage = "Mailbox connection key reset to not initialized; pending and saved pairing state are clear. | domain=MailboxKeyRecovery | code=mailbox_key_reset_not_initialized"
        } catch {
            refreshMailboxKeyDiagnosticState()
            statusIsError = true
            statusMessage = "Mailbox connection key recovery failed: \(describe(error))"
        }
    }

    func bootstrap() async {
        guard !terminalRecoveryRequestIsActive else { return }
        guard !terminalTransitionRequestIsActive else { return }
        let capturedRetryGeneration = bootstrapRetryGeneration
        let attemptID: UUID
        let attemptTask: Task<Void, Never>
        if let existingAttemptID = bootstrapAttemptID,
           let existingTask = bootstrapTask {
            attemptID = existingAttemptID
            attemptTask = existingTask
        } else {
            attemptID = UUID()
            let task = Task { @MainActor [weak self] in
                guard let self else { return }
                await self.performBootstrap()
                self.finishBootstrapAttempt(attemptID)
            }
            bootstrapTask = task
            bootstrapAttemptID = attemptID
            attemptTask = task
        }
        let waiterID = UUID()
        await withTaskCancellationHandler {
            guard !Task.isCancelled else { return }
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume()
                } else if bootstrapAttemptID == attemptID, bootstrapTask != nil {
                    bootstrapWaiters[waiterID] = continuation
                } else {
                    continuation.resume()
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelBootstrapWaiter(waiterID, attemptID: attemptID)
            }
        }
        if attemptTask.isCancelled,
           !Task.isCancelled,
           capturedRetryGeneration == bootstrapRetryGeneration {
            await attemptTask.value
            await bootstrap()
        }
    }

    private func finishBootstrapAttempt(_ attemptID: UUID) {
        guard bootstrapAttemptID == attemptID else { return }
        bootstrapTask = nil
        bootstrapAttemptID = nil
        let waiters = Array(bootstrapWaiters.values)
        bootstrapWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    private func cancelBootstrapWaiter(_ waiterID: UUID, attemptID: UUID) {
        guard let waiter = bootstrapWaiters.removeValue(forKey: waiterID) else { return }
        waiter.resume()
        if bootstrapWaiters.isEmpty, bootstrapAttemptID == attemptID {
            bootstrapTask?.cancel()
        }
    }

    private func retryBootstrapAfterRecoveryIfNeeded() async {
        if bootstrapTask != nil { await bootstrap() }
        guard !bootstrapCompleted else { return }
        await bootstrap()
    }

    private func performBootstrap() async {
        #if os(iOS)
        let inheritedUploadCancellation = await cancelInheritedLegacyUploads()
        if !inheritedUploadCancellation.fullyFinalized {
            backgroundSyncStatus = "Inherited background upload cleanup is still finalizing; automatic transfers remain blocked."
            return
        } else if inheritedUploadCancellation.cancelledCount > 0 {
            backgroundSyncStatus = "Cancelled \(inheritedUploadCancellation.cancelledCount) inherited background upload task(s) before private-state migration."
        }
        #endif
        guard await recoverPendingOutboxClearIfNeeded() else { return }
        guard !Task.isCancelled else { return }
        if !backgroundSyncEnabled {
            guard await drainBackgroundPayloadCancellation() else {
                backgroundSyncStatus = "Background transfer cleanup is still finalizing; bootstrap remains fail-closed."
                return
            }
        }
        guard !Task.isCancelled else { return }
        await resumePendingPairingIfNeeded()
        guard !Task.isCancelled else { return }
        reloadCommittedReceiverSettings()
        refreshPendingPairingState()
        let preparedGeneration = settingsStore.receiverSettingsGenerationToken
        let preparedRetryGeneration = bootstrapRetryGeneration
        let preparationFailure: String?
        do {
            #if os(iOS)
            let barrier = BackgroundURLSessionOutboxUploader.CollectionBarrier()
            defer { barrier.release() }
            #endif
            preparationFailure = try await runWithExclusiveDirectOutboxTransfer(retainBackgroundHead: {
                #if os(iOS)
                return try await !self.retainCurrentUploads(through: barrier).isEmpty
                #else
                return false
                #endif
            }) {
                do {
                    try await self.preparePrivateStorageForUploadAdmission()
                    return Optional<String>.none
                } catch {
                    return self.describe(error)
                }
            }
        } catch {
            preparationFailure = describe(error)
        }
        guard !Task.isCancelled,
              preparedGeneration == settingsStore.receiverSettingsGenerationToken,
              preparedRetryGeneration == bootstrapRetryGeneration,
              !taskUIPublicationIsSuppressed else { return }
        if let preparationFailure {
            refreshPendingOutboxCount()
            if outbox?.requiresLegacyDirectDrain == true { noteDirectHold(.legacyLedger); return }
            statusIsError = true
            statusMessage = "Private upload storage needs recovery before sync can start: \(preparationFailure)"
            return
        }
        guard !Task.isCancelled else { return }
        bootstrapCompleted = true
        activateAutomaticSyncIfReady()
        if hasPendingPairing, !statusIsError {
            statusIsError = true
            statusMessage = "Pairing recovery is still pending. Automatic sync remains paused until recovery succeeds or you cancel it."
        }
    }

    private func recoverPendingOutboxClearIfNeeded() async -> Bool {
        try? retryPrivateStoreInitialization()
        let rawRecoveryIsRequested = outboxDirectoryURL.map {
            FileOutbox.destructiveRecoveryIsRequested(directory: $0)
        } ?? false
        guard outbox?.destructiveRecoveryIsRequested == true
            || rawRecoveryIsRequested else { return true }
        privateStorageAdmissionReady = false
        hasPendingOutboxDeletion = true
        automaticSyncRuntime?.stopAdmission()
        guard await drainTerminalBackgroundPayloadCancellation() else {
            statusIsError = true
            statusMessage = "Queued-upload deletion recovery is waiting for background transfer cleanup to finish. Uploads remain blocked."
            backgroundSyncStatus = "Background transfer cleanup is still finalizing; queued-upload deletion remains fail-closed."
            return false
        }
        do {
            let recovery = try resetPrivateSyncStateAndOutbox()
            self.outbox = recovery.outbox
            let removedCount = recovery.removedPayloadCount
            outboxIdentityMigrationReady = true
            hasPendingPrivateStorageRecovery = false
            hasTransientPrivateStorageFailure = false
            refreshPendingOutboxCount()
            statusIsError = false
            statusMessage = "Finished the interrupted deletion of \(removedCount) queued upload(s)."
            return true
        } catch {
            refreshPendingOutboxCount()
            statusIsError = true
            statusMessage = "Queued-upload deletion recovery failed. Uploads remain blocked: \(describe(error))"
            return false
        }
    }

    func resumePendingPairingIfNeeded() async {
        await runTrackedPairingOperation(kind: .bootstrapRecovery) { [weak self] in
            await self?.performResumePendingPairingIfNeeded()
        }
    }

    private func performResumePendingPairingIfNeeded() async {
        guard !taskUIPublicationIsSuppressed,
              connectionTerminalBarrier.admissionIsOpen else {
            return
        }
        let recoverCommittedReceiverRemoval: Bool
        let recoverNativeCancellation: Bool
        do {
            recoverNativeCancellation = try pairingCoordinator.hasPendingCancellationRecovery()
                && pairingStateStore.loadPending()?.mailboxBootstrap != nil
            recoverCommittedReceiverRemoval = try !recoverNativeCancellation
                && settingsStore.committedReceiverRemovalCancellationGeneration() != nil
            if recoverNativeCancellation {
                try retryPrivateStoreInitialization()
            }
        } catch {
            return
        }
        if !recoverCommittedReceiverRemoval {
            guard !hasPendingPrivateStorageRecovery, outboxIdentityMigrationReady else { return }
        }
        guard !isPairing else { return }
        guard (try? pairingCoordinator.hasPendingPairing()) != false else { return }
        isPairing = true
        defer {
            if !taskUIPublicationIsSuppressed {
                isPairing = false
                finishPairingAttempt()
            }
        }
        do {
            hasPendingPairing = true
            if try pairingCoordinator.hasPendingCancellationRecovery() {
                let transition = try await performTerminalConnectionTransitionWhileHoldingRequestGate(
                    cancelPairingOperation: false,
                    purpose: .cancelPairing,
                    advanceGeneration: false,
                    recoverCommittedReceiverRemoval: recoverCommittedReceiverRemoval
                ) { expectedGeneration in
                    if recoverCommittedReceiverRemoval {
                        try self.pairingStateStore.resetPrivatePairingState()
                        try self.settingsStore.resetInvalidConnectionRecord()
                        return true
                    }
                    if recoverNativeCancellation {
                        _ = try await self.pairingCoordinator.resumePendingPairing(
                            expectedGeneration: expectedGeneration
                        )
                        return true
                    }
                    return try self.pairingCoordinator.finishPendingCancellationIfNeeded(
                        expectedGeneration: expectedGeneration
                    )
                }
                try requireCommittedConnectionGenerationWhileHoldingRequestGate(transition.committedGeneration)
                reloadCommittedReceiverSettings()
                pairingFailurePresentation = nil
                if recoverNativeCancellation {
                    statusIsError = transition.postCommitRecoveryRequired
                    statusMessage = transition.postCommitRecoveryRequired
                        ? "Cancelled pending pairing. Private cleanup will finish during recovery."
                        : "Cancelled pending pairing. Start a fresh pairing invitation."
                }
                return
            }
            let previousGeneration = settingsStore.receiverSettingsGenerationToken
            let transition = try await performTerminalConnectionTransitionWhileHoldingRequestGate(
                cancelPairingOperation: false,
                // Preservation also covers a committed credential awaiting only
                // local cleanup after the pending Keychain item failed to retire.
                advanceGeneration: try pairingStateStore.loadPending()?.mailboxBootstrap == nil
                    && !pairingCoordinator.pendingCredentialIsPromoted(),
                diagnosePairingCommitBarriers: true
            ) { expectedGeneration in
                try await self.pairingCoordinator.resumePendingPairing(
                    expectedGeneration: expectedGeneration
                )
            }
            guard let credential = transition.result else {
                reloadCommittedReceiverSettings()
                pairingFailurePresentation = nil
                return
            }
            try requireCommittedConnectionGenerationWhileHoldingRequestGate(transition.committedGeneration)
            applyCommittedPairingCredential(
                credential,
                previousGeneration: previousGeneration
            )
        } catch {
            reloadCommittedReceiverSettings()
            publishPairingFailure(
                "Finishing the previous pairing attempt failed",
                error: error
            )
        }
    }

    func cancelPendingPairing() async {
        guard !terminalRecoveryRequestIsActive else {
            publishPairingFailure("Another terminal recovery is already in progress.")
            return
        }
        terminalRecoveryRequestIsActive = true
        defer {
            terminalRecoveryRequestIsActive = false
            activateAutomaticSyncIfReady()
        }
        pairingFailurePresentation = nil
        let expectedGeneration = settingsStore.receiverSettingsGenerationToken
        do {
            try requireTrustedEmptyOutboxForConnectionTransition(
                outboxIdentityAdmissionWasReady: outboxIdentityMigrationReady
            )
            try pairingCoordinator.beginPendingCancellation(
                expectedGeneration: expectedGeneration
            )
        } catch {
            publishPairingFailure(
                "Preparing pending pairing cancellation failed",
                error: error
            )
            return
        }
        pairingRequestEpoch.invalidate()
        bootstrapRetryGeneration &+= 1
        let bootstrapTaskToCancel = bootstrapTask
        let pairingTaskToCancel = pairingTask
        bootstrapTaskToCancel?.cancel()
        pairingTaskToCancel?.cancel()
        await pairingTaskToCancel?.value
        await bootstrapTaskToCancel?.value
        guard terminalRequestLifecycleSnapshot.admitsUserAction else {
            publishPairingFailure(
                "Pending pairing cancellation is committed and will finish during recovery."
            )
            return
        }
        do {
            try await withTerminalTransitionRequestGate { [self] in
                await self.performCancelPendingPairingWhileHoldingRequestGate()
            }
        } catch {
            publishPairingFailure(
                "Pending pairing cancellation is committed and will finish during recovery."
            )
        }
    }

    private func performCancelPendingPairingWhileHoldingRequestGate() async {
        pairingRequestEpoch.invalidate()
        hasPendingPairing = true
        automaticSyncRuntime?.stopAdmission()
        do {
            let transition = try await performTerminalConnectionTransitionWhileHoldingRequestGate(
                cancelPairingOperation: true,
                purpose: .cancelPairing,
                advanceGeneration: false
            ) { expectedGeneration in
                let outcome = try self.pairingCoordinator.cancelPendingPairing(
                    expectedGeneration: expectedGeneration
                )
                if outcome == .committedCleanupPending,
                   try self.pairingStateStore.loadPending()?.mailboxBootstrap != nil {
                    _ = try await self.pairingCoordinator.resumePendingPairing(
                        expectedGeneration: expectedGeneration
                    )
                    return ReceiverPairingCancellationOutcome.completed
                }
                return outcome
            }
            try requireCommittedConnectionGenerationWhileHoldingRequestGate(transition.committedGeneration)
            reloadCommittedReceiverSettings()
            let cancellationCleanupRecoveryRequired =
                transition.result == .committedCleanupPending
            let cleanupRecoveryRequired =
                cancellationCleanupRecoveryRequired
                || transition.postCommitRecoveryRequired
            if cancellationCleanupRecoveryRequired {
                privateStorageAdmissionReady = false
                outboxIdentityMigrationReady = false
                hasPendingPrivateStorageRecovery = true
                automaticSyncRuntime?.stopAdmission()
            }
            hasPendingPairing = ((try? pairingCoordinator.hasPendingPairing()) ?? false)
                || cancellationCleanupRecoveryRequired
            if cleanupRecoveryRequired {
                statusIsError = true
                statusMessage = "Cancelled pending pairing. Private cleanup will finish during recovery."
            } else {
                statusIsError = false
                statusMessage = "Cancelled pending pairing. Start a fresh pairing invitation."
            }
        } catch {
            reloadCommittedReceiverSettings()
            hasPendingPairing = true
            receiverSettingsSaved = false
            publishPairingFailure("Cancelling pending pairing failed", error: error)
        }
    }

    private func runTrackedPairingOperation(
        kind: PairingOperationCategory = .userInitiated,
        skipAfterBootstrapRecovery: Bool = false,
        _ operation: @escaping @MainActor () async -> Void
    ) async {
        guard !terminalRecoveryRequestIsActive else { return }
        let allowsClosedPayloadAdmission = kind == .bootstrapRecovery
        guard terminalUserActionAdmissionIsOpen,
              allowsClosedPayloadAdmission || connectionTerminalBarrier.admissionIsOpen else {
            return
        }
        let capturedPairingRequestEpoch = pairingRequestEpoch.capture()
        if let existingTask = pairingTask {
            let existingAttemptID = pairingAttemptID
            let existingKind = pairingOperationKind
            await existingTask.value
            if pairingAttemptID == existingAttemptID {
                pairingTask = nil
                pairingAttemptID = nil
                pairingOperationKind = nil
            }
            guard pairingRequestEpoch.isCurrent(capturedPairingRequestEpoch) else {
                return
            }
            guard PairingOperationSequencingPolicy.shouldRunAfterWaiting(
                existing: existingKind,
                requested: kind,
                matchesPendingBootstrapInvitation: skipAfterBootstrapRecovery
            ) else {
                return
            }
            if let queuedUserTask = pairingTask {
                await queuedUserTask.value
                return
            }
        }
        guard terminalUserActionAdmissionIsOpen,
              allowsClosedPayloadAdmission || connectionTerminalBarrier.admissionIsOpen,
              pairingRequestEpoch.isCurrent(capturedPairingRequestEpoch) else {
            return
        }
        let attemptID = UUID()
        let task = Task { @MainActor in
            do {
                try await withTerminalTransitionRequestGate(
                    allowDuringActiveBootstrap: kind == .bootstrapRecovery
                ) {
                    await operation()
                }
            } catch {
                return
            }
        }
        pairingAttemptID = attemptID
        pairingOperationKind = kind
        pairingTask = task
        await task.value
        if pairingAttemptID == attemptID {
            pairingTask = nil
            pairingAttemptID = nil
            pairingOperationKind = nil
        }
        guard !Task.isCancelled else { return }
        activateAutomaticSyncIfReady()
    }

    private func cancelPairingOperationIfNeeded() async {
        guard let task = pairingTask else { return }
        pairingTask = nil
        pairingAttemptID = nil
        pairingOperationKind = nil
        task.cancel()
        await task.value
    }

    private func finishPairingAttempt() {
        refreshPendingPairingState()
        refreshMailboxKeyDiagnosticState()
        guard !Task.isCancelled else {
            automaticSyncRuntime?.stopAdmission()
            return
        }
        activateAutomaticSyncIfReady()
    }

    private func refreshPendingPairingState() {
        try? readPendingPairingState()
    }

    private func readPendingPairingState() throws {
        do {
            hasPendingPairing = try pairingCoordinator.hasPendingPairing()
            pairingStoreUnreadable = false
        } catch {
            pairingStoreUnreadable = true
            hasPendingPairing = true
            privateStorageAdmissionReady = false
            automaticSyncRuntime?.suspendUploadAdmission()
            throw error
        }
    }

    private func refreshMailboxKeyDiagnosticState() {
        mailboxKeyDiagnosticState = mailboxKeyStore.diagnosticState()
    }

    private func reloadCommittedReceiverSettings() {
        guard !taskUIPublicationIsSuppressed else { return }
        let savedBearerToken = try? settingsStore.loadBearerToken()
        receiverURLString = settingsStore.receiverURLString
        bearerToken = savedBearerToken ?? ""
        receiverSettingsSaved = savedBearerToken != nil && (Self.receiverSettingsAreComplete(
            urlString: receiverURLString,
            bearerToken: bearerToken
        ) || committedMailboxBindingID != nil) && settingsStore.receiverBindingID != nil
            && outboxIdentityMigrationReady
    }

    private func requireTrustedEmptyOutboxForConnectionTransition(
        outboxIdentityAdmissionWasReady: Bool,
        expectedGeneration: String? = nil,
        recoverCommittedReceiverRemoval: Bool = false,
        diagnosePairingCommitBarriers: Bool = false
    ) throws {
        guard let outbox else {
            if diagnosePairingCommitBarriers {
                throw ReceiverPairingCommitBarrierError.outboxUnavailable
            }
            throw CompanionPrivateStorageError.outboxUnavailable
        }
        let pendingItemCount: Int
        let receiptsBlockTransition: Bool
        do {
            pendingItemCount = try outbox.pendingQueueSnapshot().count
            let hold = try outbox.acceptedFinalizationHold()
            if !taskUIPublicationIsSuppressed { acceptedFinalizationHold = hold }
            if hold != nil {
                receiptsBlockTransition = true
            } else if pendingItemCount == 0, settingsStore.activeTransport == .directHTTP,
                      let binding = settingsStore.receiverBindingID, try !heldReceiptIDs(binding: binding).isEmpty {
                // A missing file can still be recoverable from the Sleep journal.
                receiptsBlockTransition = true
            } else if pendingItemCount == 0 {
                let mayRetirePlainDirectReceipts = outboxIdentityAdmissionWasReady
                    && !outbox.destructiveRecoveryIsRequested
                    && !recoverCommittedReceiverRemoval
                    && settingsStore.activeTransport == .directHTTP
                    && (expectedGeneration == nil || expectedGeneration == settingsStore.receiverSettingsGenerationToken)
                // This runs before invalidating the old generation, and is checked again after drain.
                receiptsBlockTransition = try !outbox.retirePlainDirectReceiptsForConnectionTransition(
                    receiverBindingID: mayRetirePlainDirectReceipts ? settingsStore.receiverBindingID : nil
                )
            } else {
                receiptsBlockTransition = false
            }
        } catch {
            if !taskUIPublicationIsSuppressed { acceptedFinalizationHold = nil }
            if diagnosePairingCommitBarriers {
                throw ReceiverPairingCommitBarrierError.outboxUnreadable
            }
            throw error
        }
        if recoverCommittedReceiverRemoval {
            guard let committedGeneration = try settingsStore
                    .committedReceiverRemovalCancellationGeneration(),
                  "g\(committedGeneration)" == expectedGeneration else {
                throw ReceiverSettingsGenerationError.staleGeneration
            }
            guard pendingItemCount == 0, !outbox.destructiveRecoveryIsRequested else {
                throw ReceiverOutboxIdentityError.receiverTransitionRequiresEmptyOutbox
            }
        } else if diagnosePairingCommitBarriers {
            if let failure = ReceiverConnectionTransitionPolicy.pairingCommitBarrierFailure(
                outboxIdentityAdmissionReady: outboxIdentityAdmissionWasReady,
                pendingItemCount: pendingItemCount,
                clearIntentIsActive: outbox.destructiveRecoveryIsRequested
            ) {
                throw failure
            }
        } else if !ReceiverConnectionTransitionPolicy.canBegin(
            outboxIdentityAdmissionReady: outboxIdentityAdmissionWasReady,
            pendingItemCount: pendingItemCount,
            clearIntentIsActive: outbox.destructiveRecoveryIsRequested
        ) {
            throw ReceiverOutboxIdentityError.receiverTransitionRequiresEmptyOutbox
        }
        if receiptsBlockTransition {
            if diagnosePairingCommitBarriers { throw ReceiverPairingCommitBarrierError.outboxNotEmpty }
            throw ReceiverOutboxIdentityError.receiverTransitionRequiresEmptyOutbox
        }
    }

    private func refreshHistoricalBackfillPublishedStateIfAllowed() {
        guard !taskUIPublicationIsSuppressed else { return }
        historicalBackfillState = historicalBackfillStateStore.state
    }

    private func beginTerminalTaskUIPublicationSuppression() {
        terminalTaskUIPublicationSuppressionDepth += 1
    }

    private func endTerminalTaskUIPublicationSuppression() {
        precondition(terminalTaskUIPublicationSuppressionDepth > 0)
        terminalTaskUIPublicationSuppressionDepth -= 1
        guard terminalTaskUIPublicationSuppressionDepth == 0 else { return }
        refreshPendingOutboxCount()
        refreshPendingPairingState()
        refreshHistoricalBackfillPublishedStateIfAllowed()
        isSyncing = false
        isCheckingConnection = false
        if pairingTask == nil {
            isPairing = false
        }
    }

    private func withTerminalTransitionRequestGate<Result>(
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

    private enum ConnectionTransitionPurpose {
        case replace, disconnect, cancelPairing
    }

    private func performTerminalConnectionTransitionWhileHoldingRequestGate<Result>(
        cancelPairingOperation: Bool,
        purpose: ConnectionTransitionPurpose = .replace,
        advanceGeneration: Bool = true,
        recoverCommittedReceiverRemoval: Bool = false,
        diagnosePairingCommitBarriers: Bool = false,
        commit: @escaping @MainActor (String) async throws -> Result
    ) async throws -> (
        result: Result,
        committedGeneration: String,
        postCommitRecoveryRequired: Bool
    ) {
        let outboxIdentityAdmissionWasReady = outboxIdentityMigrationReady
        let originalGeneration = settingsStore.receiverSettingsGenerationToken
        // Reject known queued work before stopping a writer that can still finish
        // a receiver-accepted response under the current generation.
        do {
            try requireTrustedEmptyOutboxForConnectionTransition(
                outboxIdentityAdmissionWasReady: outboxIdentityAdmissionWasReady,
                expectedGeneration: originalGeneration,
                recoverCommittedReceiverRemoval: recoverCommittedReceiverRemoval,
                diagnosePairingCommitBarriers: diagnosePairingCommitBarriers
            )
        } catch {
            if (try? outbox?.hasPendingDirectSleepCleanup()) == true {
                await restorePrivateStorageAdmissionAfterFailedConnectionTransition()
            }
            throw error
        }
        let resumeDiagnostics = automaticSyncDiagnosticStore.suspendRecording()
        defer { resumeDiagnostics() }
        invalidateActivityDiagnostics()
        beginTerminalTaskUIPublicationSuppression()
        if cancelPairingOperation {
            await cancelPairingOperationIfNeeded()
        }
        var previousBindingID: String?
        let transition: (result: Result, committedGeneration: String)
        do {
            transition = try await connectionTerminalBarrier.performRecovery(
            closeAdmission: {
                previousBindingID = self.settingsStore.receiverBindingID
                self.privateStorageAdmissionReady = false
                self.outboxIdentityMigrationReady = false
                self.automaticSyncRuntime?.stopAdmission()
            },
            cancelAndAwaitPairing: {
                if cancelPairingOperation {
                    await self.cancelPairingOperationIfNeeded()
                }
            },
            cancelAndAwaitForegroundPayloads: {
                await self.cancelAndAwaitForegroundPayloadTasks()
            },
            drainBackgroundPayloads: {
                if let terminalBackgroundPayloadDrain = self.terminalBackgroundPayloadDrain {
                    return await terminalBackgroundPayloadDrain()
                }
                return await self.drainBackgroundPayloadCancellation()
            },
            commit: {
                guard self.settingsStore.receiverSettingsGenerationToken == originalGeneration,
                      self.settingsStore.receiverBindingID == previousBindingID else {
                    throw ReceiverSettingsGenerationError.staleGeneration
                }
                try self.requireTrustedEmptyOutboxForConnectionTransition(
                    outboxIdentityAdmissionWasReady: outboxIdentityAdmissionWasReady,
                    expectedGeneration: originalGeneration,
                    recoverCommittedReceiverRemoval: recoverCommittedReceiverRemoval,
                    diagnosePairingCommitBarriers: diagnosePairingCommitBarriers
                )
                // Pending pairing can commit before bootstrap opens upload
                // admission. Migrate a legacy FIFO under its original binding.
                if !recoverCommittedReceiverRemoval {
                    let binding = try self.settingsStore.ensureAtomicConnectionRecord()
                    guard let outbox = self.outbox else { throw ReceiverPairingStateError.outboxUnavailable }
                    // A Direct disconnect may resume between its marker writes
                    // and credential removal. Verify authority after the drain.
                    let cancellingDirect = try purpose == .cancelPairing
                        && self.pairingCoordinator.isCancellingDirectConnection(expectedGeneration: originalGeneration)
                    if purpose != .disconnect && !cancellingDirect {
                        try self.pairingStateStore.prepareObservationOrder(in: outbox, binding: binding)
                    }
                    if diagnosePairingCommitBarriers, binding != nil, try outbox.hasIssuedObservation(),
                       try !self.pairingCoordinator.pendingCredentialIsPromoted() {
                        throw ReceiverPairingStateError.orderedSource
                    }
                }
                // With admission closed and drained, keep this check and any
                // preliminary generation write in the same MainActor turn.
                let expectedGeneration: String
                if advanceGeneration {
                    do {
                        expectedGeneration = try self.settingsStore.invalidateReceiverSettingsGeneration(
                            expectedGeneration: originalGeneration
                        )
                    } catch {
                        if diagnosePairingCommitBarriers {
                            throw ReceiverPairingCommitBarrierError.generationInvalidationFailed
                        }
                        throw error
                    }
                } else {
                    expectedGeneration = originalGeneration
                }
                let result = try await commit(expectedGeneration)
                self.invalidateActivityDiagnostics()
                let committedBindingID = self.settingsStore.receiverBindingID
                if committedBindingID != previousBindingID {
                    self.sleepSourceKey = nil
                    do {
                        try self.cursorStore?.resetAll()
                        self.cursorStateNeedsRecovery = false
                    } catch {
                        self.cursorStore = nil
                        self.cursorStateNeedsRecovery = false
                        self.hasTransientPrivateStorageFailure = true
                        self.privateStorageAdmissionReady = false
                    }
                    self.coreLaneUploadProofStore.resetAll()
                    self.historicalBackfillStateStore.reset()
                    self.refreshHistoricalBackfillPublishedStateIfAllowed()
                }
                return (
                    result: result,
                    committedGeneration: self.settingsStore.receiverSettingsGenerationToken
                )
            }
            )
        } catch {
            endTerminalTaskUIPublicationSuppression()
            await restorePrivateStorageAdmissionAfterFailedConnectionTransition()
            if diagnosePairingCommitBarriers,
               error as? ReceiverConnectionTerminalBarrierError
                == .backgroundPayloadCancellationNotFinalized {
                throw ReceiverPairingCommitBarrierError
                    .backgroundPayloadCancellationNotFinalized
            }
            throw error
        }
        endTerminalTaskUIPublicationSuppression()
        do {
            try await preparePrivateStorageForUploadAdmission()
        } catch {
            privateStorageAdmissionReady = false
            outboxIdentityMigrationReady = false
            return (
                result: transition.result,
                committedGeneration: transition.committedGeneration,
                postCommitRecoveryRequired: true
            )
        }
        return (
            result: transition.result,
            committedGeneration: transition.committedGeneration,
            postCommitRecoveryRequired: false
        )
    }

    private func restorePrivateStorageAdmissionAfterFailedConnectionTransition() async {
        do {
            if try pairingCoordinator.hasPendingCancellationRecovery() {
                privateStorageAdmissionReady = false
                outboxIdentityMigrationReady = false
                return
            }
            try await preparePrivateStorageForUploadAdmission()
        } catch is FileOutbox.MissingObservationOrder {
            // Queue identity passed validation before the order check. Keep
            // disconnect available after an interrupted drain or replacement.
            privateStorageAdmissionReady = false
        } catch {
            privateStorageAdmissionReady = false
            outboxIdentityMigrationReady = false
        }
    }

    private func cancelAndAwaitForegroundPayloadTasks() async {
        let catchUpTask = foregroundCatchUpTask
        foregroundCatchUpTask = nil
        catchUpTask?.cancel()
        let activeSyncTasks = Array(trackedSyncTasks.values)
        trackedSyncTasks.removeAll()
        activeSyncTasks.forEach { $0.cancel() }
        for task in activeSyncTasks {
            await task.value
        }
        await catchUpTask?.value
    }

    private func drainTerminalBackgroundPayloadCancellation() async -> Bool {
        let completionBarrier = AsyncCompletionBarrier<UUID>()
        let operationID = UUID()
        let result = TerminalBackgroundPayloadDrainResult()
        let drainTask = Task { @MainActor [self] in
            if let terminalBackgroundPayloadDrain {
                result.value = await terminalBackgroundPayloadDrain()
            } else {
                result.value = await drainBackgroundPayloadCancellation()
            }
            await completionBarrier.complete(operationID)
        }
        let completed = await completionBarrier.wait(
            for: Set([operationID]),
            timeout: TimeInterval(terminalRecoveryDrainTimeoutNanoseconds) / 1_000_000_000
        )
        guard completed else {
            drainTask.cancel()
            return false
        }
        return result.value
    }

    private func drainBackgroundPayloadCancellation() async -> Bool {
        #if os(iOS)
        await cancelBackgroundOutboxSchedulingIfNeeded()
        if let platformBackgroundPayloadDrain {
            return await platformBackgroundPayloadDrain()
        }
        let cancellationResult = await BackgroundURLSessionOutboxUploader.shared
            .cancelPendingUploads()
        let legacyCancellationResult = await BackgroundURLSessionOutboxUploader.shared
            .cancelInheritedLegacyUploads()
        let hasPendingUploadTasks = await BackgroundURLSessionOutboxUploader.shared
            .hasPendingUploadTasks()
        return BackgroundUploadCancellationPolicy.canBeginDirectTransfer(
            cancellationWasFullyFinalized: cancellationResult.fullyFinalized
                && legacyCancellationResult.fullyFinalized,
            hasPendingUploadTasks: hasPendingUploadTasks
        )
        #else
        return true
        #endif
    }

    private func requireUnchangedConnectionGenerationDuringRecovery(
        _ expectedGeneration: String
    ) throws {
        try Task.checkCancellation()
        guard settingsStore.receiverSettingsGenerationToken == expectedGeneration else {
            throw CancellationError()
        }
    }

    private func requireCommittedConnectionGenerationWhileHoldingRequestGate(
        _ expectedGeneration: String
    ) throws {
        guard settingsStore.receiverSettingsGenerationToken == expectedGeneration else {
            throw CancellationError()
        }
    }

    private func requireCurrentConnectionGeneration(_ expectedGeneration: String) throws {
        try Task.checkCancellation()
        guard connectionTerminalBarrier.allowsPostResponseMutation(
            capturedGeneration: expectedGeneration,
            currentGeneration: settingsStore.receiverSettingsGenerationToken
        ) else {
            throw CancellationError()
        }
    }

    private func captureReceiverSyncProgressScope() throws -> (FileSyncCursorStore, ReceiverSyncProgressScope) {
        try Task.checkCancellation()
        guard let cursorStore else {
            throw CompanionPrivateStorageError.cursorStoreUnavailable
        }
        guard let receiverBindingID = settingsStore.receiverBindingID else {
            throw CompanionPrivateStorageError.receiverIdentityUnavailable
        }
        let scope = ReceiverSyncProgressScope(
            receiverBindingID: receiverBindingID,
            connectionGeneration: settingsStore.receiverSettingsGenerationToken
        )
        try requireCurrentReceiverSyncProgressScope(scope)
        return (cursorStore, scope)
    }

    private func requireCurrentReceiverSyncProgressScope(
        _ scope: ReceiverSyncProgressScope,
        deliveryGeneration: String? = nil
    ) throws {
        try requireCurrentConnectionGeneration(scope.connectionGeneration)
        guard settingsStore.receiverBindingID == scope.receiverBindingID,
              deliveryGeneration == nil || deliveryGeneration == scope.connectionGeneration else {
            throw CancellationError()
        }
    }

    private func activateAutomaticSyncIfReady(scheduleOutbox: Bool = true) {
        automaticSyncRuntime?.activateIfReady(scheduleOutbox: scheduleOutbox)
    }

    func dismissPairingInputError() {
        guard pairingInputError != nil else { return }
        statusIsError = false
        statusMessage = "Enter a private setup link or an invitation code."
    }

    func importPairingText() async {
        await runTrackedPairingOperation { [weak self] in
            await self?.performImportPairingText()
        }
    }

    private func performImportPairingText() async {
        guard !taskUIPublicationIsSuppressed,
              connectionTerminalBarrier.admissionIsOpen else {
            return
        }
        setupLinkReplacementFailure = nil
        guard privateStorageAdmissionReady, !hasPendingPrivateStorageRecovery else {
            statusIsError = true
            statusMessage = "Reset unreadable private sync state before importing a new setup link."
            return
        }
        guard !isPairing else { return }
        pairingFailurePresentation = nil
        pairingInputError = nil
        let trimmed = pairingImportText.trimmingCharacters(in: .whitespacesAndNewlines)
        isPairing = true
        defer {
            if !taskUIPublicationIsSuppressed {
                isPairing = false
                finishPairingAttempt()
            }
        }
        do {
            let material = try ReceiverPairingMaterial.decode(trimmed)
            try await applyPairingMaterial(material)
            pairingImportText = ""
        } catch {
            publishPairingFailure("Setup link import failed", error: error)
        }
    }

    func importPairingURL(_ url: URL) async {
        guard !taskUIPublicationIsSuppressed else { return }
        pairingFailurePresentation = nil
        pairingInputError = nil
        let pendingPairingExists: Bool
        do {
            pendingPairingExists = try pairingCoordinator.hasPendingPairing()
        } catch {
            hasPendingPairing = true
            publishPairingFailure(
                "Could not read the saved pending pairing. Recover private storage before opening another setup link."
            )
            return
        }
        let matchesPendingBootstrapInvitation: Bool
        do {
            let material = try ReceiverPairingMaterial(deepLink: url)
            if case .invitation(let invitation) = material {
                matchesPendingBootstrapInvitation = (
                    try pairingCoordinator.pendingPairingMatches(invitation)
                )
            } else {
                matchesPendingBootstrapInvitation = false
            }
        } catch {
            matchesPendingBootstrapInvitation = false
        }
        let decision = ReceiverIncomingPairingPolicy.decision(
            hasPendingPairing: pendingPairingExists,
            matchesPendingInvitation: matchesPendingBootstrapInvitation
        )
        switch decision {
        case .rejectDifferentPending:
            hasPendingPairing = true
            automaticSyncRuntime?.stopAdmission()
            publishPairingFailure(
                "A different pairing is already pending. Retry it, or clear the pending pairing and saved connection before opening this setup link again."
            )
            return
        case .resumeMatchingPending:
            await bootstrap()
            return
        case .importIncoming:
            await bootstrap()
        }
        await runTrackedPairingOperation { [weak self] in
            await self?.performImportPairingURL(url)
        }
    }

    private func performImportPairingURL(_ url: URL) async {
        guard !taskUIPublicationIsSuppressed,
              connectionTerminalBarrier.admissionIsOpen else {
            return
        }
        setupLinkReplacementFailure = nil
        guard privateStorageAdmissionReady, !hasPendingPrivateStorageRecovery else {
            statusIsError = true
            statusMessage = "Reset unreadable private sync state before opening a new setup link."
            return
        }
        guard !isPairing else { return }
        isPairing = true
        defer {
            if !taskUIPublicationIsSuppressed {
                isPairing = false
                finishPairingAttempt()
            }
        }
        do {
            let material = try ReceiverPairingMaterial(deepLink: url)
            try await applyPairingMaterial(material)
        } catch {
            publishPairingFailure("Setup link failed", error: error)
        }
    }

    func redeemManualPairing() async {
        await runTrackedPairingOperation { [weak self] in
            await self?.performRedeemManualPairing()
        }
    }

    private func performRedeemManualPairing() async {
        guard !taskUIPublicationIsSuppressed,
              connectionTerminalBarrier.admissionIsOpen else {
            return
        }
        guard privateStorageAdmissionReady, !hasPendingPrivateStorageRecovery else {
            statusIsError = true
            statusMessage = "Reset unreadable private sync state before entering a new setup code."
            return
        }
        guard !isPairing else { return }
        pairingFailurePresentation = nil
        pairingInputError = nil
        isPairing = true
        defer {
            if !taskUIPublicationIsSuppressed {
                isPairing = false
                finishPairingAttempt()
            }
        }
        do {
            let manualPairing = try ReceiverManualPairing(
                serverURLString: manualPairingServer,
                invitationCode: manualPairingCode
            )
            statusIsError = false
            statusMessage = "Redeeming temporary pairing invitation..."
            hasPendingPairing = true
            let previousGeneration = settingsStore.receiverSettingsGenerationToken
            let transition = try await performTerminalConnectionTransitionWhileHoldingRequestGate(
                cancelPairingOperation: false,
                diagnosePairingCommitBarriers: true
            ) { expectedGeneration in
                try await self.pairingCoordinator.pair(
                    manualPairing: manualPairing,
                    expectedGeneration: expectedGeneration
                )
            }
            let credential = transition.result
            try requireCommittedConnectionGenerationWhileHoldingRequestGate(transition.committedGeneration)
            applyCommittedPairingCredential(
                credential,
                previousGeneration: previousGeneration
            )
            manualPairingServer = ""
            manualPairingCode = ""
        } catch {
            publishPairingFailure("Manual pairing failed", error: error)
        }
    }

    private func applyPairingMaterial(_ material: ReceiverPairingMaterial) async throws {
        switch material {
        case .legacy(let bundle):
            if hasPendingPairing {
                throw ReceiverPairingStateError.pendingPairingConflict
            }
            guard try !settingsStore.receiverSettingsAreCleared() else {
                throw ReceiverPairingStateError.enrollmentRequired
            }
            let isReplacingConnection = receiverSettingsSaved
            let previousGeneration = settingsStore.receiverSettingsGenerationToken
            do {
                let transition = try await performTerminalConnectionTransitionWhileHoldingRequestGate(
                    cancelPairingOperation: false,
                    diagnosePairingCommitBarriers: true
                ) { expectedGeneration in
                    guard let outbox = self.outbox else { throw ReceiverPairingStateError.outboxUnavailable }
                    if try outbox.hasIssuedObservation() {
                        throw ReceiverPairingStateError.orderedSource
                    }
                    try self.settingsStore.saveImportedCredential(
                        receiverURLString: bundle.receiverURLString,
                        bearerToken: bundle.bearerToken,
                        expectedGeneration: expectedGeneration,
                        rotateBindingID: true
                    )
                }
                try requireCommittedConnectionGenerationWhileHoldingRequestGate(
                    transition.committedGeneration
                )
                applyCommittedPairingConnection(
                    receiverURL: bundle.receiverURLString,
                    token: bundle.bearerToken,
                    label: bundle.label,
                    previousGeneration: previousGeneration
                )
            } catch let error as ReceiverPairingCommitBarrierError
                where isReplacingConnection && error == .backgroundPayloadCancellationNotFinalized {
                setupLinkReplacementFailure =
                    "Background upload cleanup is still in progress. Your saved connection was not replaced. Try again after cleanup finishes."
                throw error
            }
        case .invitation(let invitation):
            let pendingPairingExists = try pairingCoordinator.hasPendingPairing()
            let matchesPendingInvitation: Bool
            if pendingPairingExists {
                matchesPendingInvitation =
                    try pairingCoordinator.pendingPairingMatches(invitation)
            } else {
                matchesPendingInvitation = false
            }
            let hasPendingCancellationRecovery =
                try pairingCoordinator.hasPendingCancellationRecovery()
            guard !hasPendingCancellationRecovery,
                  !pendingPairingExists || matchesPendingInvitation else {
                throw ReceiverPairingStateError.pendingPairingConflict
            }
            let preservesPendingNativeAuthority =
                pendingPairingExists
                && matchesPendingInvitation
                && invitation.mailboxBootstrap != nil
            statusIsError = false
            statusMessage = "Redeeming temporary pairing invitation..."
            hasPendingPairing = true
            let previousGeneration = settingsStore.receiverSettingsGenerationToken
            let transition = try await performTerminalConnectionTransitionWhileHoldingRequestGate(
                cancelPairingOperation: false,
                advanceGeneration: try !preservesPendingNativeAuthority && !pairingCoordinator.pendingCredentialIsPromoted(),
                diagnosePairingCommitBarriers: true
            ) { expectedGeneration in
                try await self.pairingCoordinator.pair(
                    invitation: invitation,
                    expectedGeneration: expectedGeneration
                )
            }
            let credential = transition.result
            let committedGeneration = transition.committedGeneration
            try requireCommittedConnectionGenerationWhileHoldingRequestGate(committedGeneration)
            applyCommittedPairingCredential(
                credential,
                previousGeneration: previousGeneration
            )
        }
    }

    private func applyCommittedPairingCredential(
        _ credential: ReceiverPairingCredential,
        previousGeneration: String
    ) {
        applyCommittedPairingConnection(
            receiverURL: credential.receiverURLString,
            token: credential.bearerToken,
            label: credential.label,
            previousGeneration: previousGeneration,
            usesMailbox: credential.mailboxIdentity != nil
        )
        refreshPendingPairingState()
    }

    private func applyCommittedPairingConnection(
        receiverURL: String,
        token: String,
        label: String,
        previousGeneration: String,
        usesMailbox: Bool = false
    ) {
        pairingFailurePresentation = nil
        pairingInputError = nil
        setupLinkReplacementFailure = nil
        receiverURLString = receiverURL
        bearerToken = token
        reloadCommittedReceiverSettings()
        let connectionChanged =
            settingsStore.receiverSettingsGenerationToken != previousGeneration
        activateAutomaticSyncIfReady(scheduleOutbox: !connectionChanged)
        if connectionChanged {
            reschedulePendingBackgroundOutboxUploadsAfterReceiverChange()
        }
        if outboxIdentityMigrationReady, settingsStore.healthUploadBindingID == nil {
            statusIsError = false
            statusMessage = describe(ReceiverPairingStateError.enrollmentRequired)
        } else if outboxIdentityMigrationReady {
            statusIsError = false
            statusMessage = usesMailbox
                ? "Connected: \(label). Encrypted batches use this app's iCloud Public Documents mailbox; keys stay on this iPhone."
                : "Connected: \(label). The device credential is stored securely on this iPhone."
        } else {
            statusIsError = true
            statusMessage = "Connected: \(label), but uploads remain blocked until you delete the quarantined queued uploads."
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

    private func recordBackgroundSyncRegistrationIfAllowed(
        at date: Date,
        succeeded: Bool,
        summary: String
    ) {
        guard terminalPayloadActionAdmissionIsOpen else { return }
        backgroundSyncStore.recordRegistration(
            at: date,
            succeeded: succeeded,
            summary: summary
        )
    }

    var automaticSyncSettingsStore: BackgroundSyncSettingsStore {
        backgroundSyncStore
    }

    var automaticSyncConnectionGeneration: String {
        settingsStore.receiverSettingsGenerationToken
    }

    var automaticSyncLaunchPreparationIsAllowed: Bool {
        backgroundSyncStore.isEnabled && healthPermissionsRequested
    }

    var automaticSyncRuntimeIsReady: Bool {
        automaticSyncReady && backgroundSyncEnabled
    }

    func automaticSyncShouldRunForegroundCatchUp(
        opportunityWasConsumed: Bool
    ) -> Bool {
        let prerequisitesAreReady = !Task.isCancelled
            && terminalPayloadActionAdmissionIsOpen
            && automaticSyncReady
            && backgroundSyncEnabled
            && canSendConnectionTest
        guard prerequisitesAreReady else { return false }
        return AutomaticSyncTriggerPolicy.admitsForegroundLaunchReconciliation(
            prerequisitesAreReady: true,
            opportunityWasConsumed: opportunityWasConsumed
        )
    }

    func installAutomaticSyncRuntime(_ runtime: AutomaticSyncRuntime) {
        automaticSyncRuntime = runtime
    }

    func setAutomaticSyncOwnerActive(_ isActive: Bool) {
        automaticSyncOwnerIsActive = isActive
    }

    func setAutomaticSyncActiveObserverCount(_ count: Int) {
        #if canImport(HealthKit)
        automaticSyncActiveObserverCount = count
        #endif
    }

    func publishAutomaticSyncForegroundCatchUpStarted() {
        guard !Task.isCancelled, automaticSyncRuntime?.launchIsCurrent != false else { return }
        backgroundSyncStatus = "Catching up after Health Bridge opened..."
    }

    func publishHealthKitUnavailableForAutomaticSync() {
        backgroundSyncStatus =
            "Automatic sync is on, but Apple Health data is not available on this device/build."
    }

    func automaticSyncObserverEntryHandler() -> @Sendable (String, UUID) -> Void {
        backgroundSyncStore.healthKitObserverEntryHandler()
    }

    func automaticSyncObserverIsCurrent(expectedConnectionGeneration: String) -> Bool {
        // Preparing private storage temporarily closes upload admission. An
        // installed observer remains current throughout that preparation.
        canRevalidateBackgroundWork && settingsStore.receiverSettingsGenerationToken == expectedConnectionGeneration
    }

    func automaticSyncSelectedEligibleTypeCodes() -> [String] {
        #if canImport(HealthKit)
        return HealthKitReadTypeCatalog.availableTypeCodes(
            forTypeCodes: automaticSyncEligibleTypeCodesForTesting ?? enabledHealthPermissionTypeCodes
        )
        #else
        return []
        #endif
    }

    #if canImport(HealthKit)
    func automaticSyncObserverHealthTypes() -> [HealthBridgeHealthType] {
        let availableQuantityTypeCodes = HealthKitReadTypeCatalog.availableTypeCodes(
            forTypeCodes: enabledBroadQuantityTypeCodes
        )
        return HealthBridgeBackgroundSync.backgroundDeliveryRegistrationPlan(
            automaticQuantityTypeCodes: availableQuantityTypeCodes
        ).observedHealthTypes
    }
    #endif

    private var unconfirmedObserverRecovery: String?

    func needsObserverRecovery(scope: String) -> Bool {
        unconfirmedObserverRecovery == scope || backgroundSyncStore.needsObserverRecovery(scope: scope)
    }

    func retryObserverRecoveryMarker(scope: String) {
        guard unconfirmedObserverRecovery == scope, canRevalidateBackgroundWork,
              automaticSyncConnectionGeneration == scope else { return }
        if backgroundSyncStore.recordMissedObserver(scope: scope) {
            unconfirmedObserverRecovery = nil
        }
    }

    func admitAutomaticSyncObserver(
        typeCode: String,
        diagnosticRunID: UUID,
        admitted: (Int) -> Void = { _ in }
    ) -> AutomaticSyncObserverEventAdmission {
        do {
            admitted(try backgroundSyncStore.admitObserver(typeCode))
            return .continueProcessing
        } catch {
            let recorded = backgroundSyncStore.recordMissedObserver(scope: automaticSyncConnectionGeneration)
            if !recorded { unconfirmedObserverRecovery = automaticSyncConnectionGeneration }
            hasTransientPrivateStorageFailure = true
            statusIsError = true
            statusMessage =
                "Apple Health change tracking could not be persisted; automatic work remains deferred: \(describe(error))"
            backgroundSyncStatus = statusMessage
            return .complete(recordUnavailableAutomaticSyncDiagnostic(
                reason: .observer(typeCode: typeCode),
                runID: diagnosticRunID,
                durableStateUnavailable: true
            ))
        }
    }

    func recordAutomaticSyncRegistrationStarted(expectedTypeCount: Int) {
        #if canImport(HealthKit)
        prepareAutomaticSyncRegistrationReconciliation(
            expectedTypeCount: expectedTypeCount
        )
        let availableQuantityTypeCount = HealthKitReadTypeCatalog.availableTypeCodes(
            forTypeCodes: enabledBroadQuantityTypeCodes
        ).count
        recordBackgroundSyncRegistrationIfAllowed(
            at: Date(),
            succeeded: false,
            summary: "HealthKit background delivery registration requested for \(expectedTypeCount) type(s); active_observers=\(automaticSyncActiveObserverCount)."
        )
        backgroundSyncStatus = "Automatic sync scope includes steps, workouts, sleep, and \(availableQuantityTypeCount) runtime-available supported quantity types. Background delivery registration is in progress; iOS still decides timing."
        #endif
    }

    func prepareAutomaticSyncRegistrationReconciliation(
        expectedTypeCount: Int
    ) {
        #if canImport(HealthKit)
        backgroundDeliveryRegistrationExpectedCount = expectedTypeCount
        backgroundDeliveryRegistrationResults = [:]
        #endif
    }

    #if canImport(HealthKit)
    func noteHealthKitBackgroundDeliveryRegistration(typeCode: String, succeeded: Bool) {
        guard terminalPayloadActionAdmissionIsOpen else { return }
        guard backgroundSyncEnabled else { return }
        backgroundDeliveryRegistrationResults[typeCode] = succeeded
        let completedCount = backgroundDeliveryRegistrationResults.count
        let expectedCount = max(backgroundDeliveryRegistrationExpectedCount, completedCount)
        let successCount = backgroundDeliveryRegistrationResults.values.filter { $0 }.count
        let failureCount = backgroundDeliveryRegistrationResults.values.filter { !$0 }.count
        let summary = "HealthKit background delivery registration \(successCount)/\(expectedCount) enabled, \(failureCount) failed; active_observers=\(automaticSyncActiveObserverCount)."
        let allResponsesReceived = completedCount >= expectedCount
        let allSucceeded = allResponsesReceived && failureCount == 0
        recordBackgroundSyncRegistrationIfAllowed(
            at: Date(),
            succeeded: allSucceeded,
            summary: summary
        )
        if allResponsesReceived, failureCount > 0 {
            backgroundSyncStatus = "HealthKit background delivery registration has \(failureCount) failure(s). Sync Now still works."
        } else if allSucceeded {
            backgroundSyncStatus = "HealthKit background delivery registered for \(successCount) type(s). iOS still decides timing."
        }
    }

    #endif

    func persistCompletedObserverAutomaticSyncDiagnostic(
        _ diagnostic: AutomaticSyncDiagnosticDraft,
        latency: TimeInterval? = nil
    ) {
        diagnostic.prepareDeferredPendingSnapshots(
            using: automaticSyncDiagnosticStore
        )
        if let latency { diagnostic.noteObserverCompletionLatency(latency) }
        guard automaticSyncDiagnosticStore.recordFinal(diagnostic.record) else {
            automaticSyncLaneDiagnosticLine =
                "Automatic-sync diagnostic completion could not be persisted."
            return
        }
        publishDiagnostic(diagnostic.record)
    }

    func schedulePendingBackgroundOutboxUploadsIfAllowed() {
        guard automaticSyncRuntime?.isPreparingProcessingGrant != true,
              terminalPayloadActionAdmissionIsOpen,
              automaticSyncReady,
              directOutboxTransferRequestCount == 0 else { return }
        #if os(iOS)
        startBackgroundOutboxScheduling(cancelExistingUploads: false)
        #endif
    }

    private func schedulePendingBackgroundOutboxUploadsAndWaitIfAllowed() async {
        guard terminalPayloadActionAdmissionIsOpen,
              automaticSyncReady,
              directOutboxTransferRequestCount == 0 else { return }
        #if os(iOS)
        startBackgroundOutboxScheduling(cancelExistingUploads: false)
        guard !Task.isCancelled, let schedulingID = backgroundOutboxSchedulingID else { return }
        // Cancelling the stream wait releases the owner without cancelling the scheduler.
        let (finished, completion) = AsyncStream<Void>.makeStream()
        let waiterID = UUID()
        backgroundOutboxSchedulingWaiters[waiterID] = (schedulingID, completion)
        defer { backgroundOutboxSchedulingWaiters.removeValue(forKey: waiterID) }
        var iterator = finished.makeAsyncIterator()
        _ = await iterator.next()
        #endif
    }

    func cancelPendingBackgroundOutboxUploads() {
        guard terminalUserActionAdmissionIsOpen else { return }
        #if os(iOS)
        Task { @MainActor in
            await cancelBackgroundOutboxSchedulingIfNeeded()
            let cancellationResult = await BackgroundURLSessionOutboxUploader.shared.cancelPendingUploads()
            let legacyCancellationResult = await BackgroundURLSessionOutboxUploader.shared
                .cancelInheritedLegacyUploads()
            if !cancellationResult.fullyFinalized
                || !legacyCancellationResult.fullyFinalized
            {
                backgroundSyncStatus = "Background upload cancellation is still finalizing; direct retry remains blocked."
            } else {
                let cancelledCount = cancellationResult.cancelledCount
                    + legacyCancellationResult.cancelledCount
                if cancelledCount > 0 {
                    backgroundSyncStatus = "Cancelled \(cancelledCount) queued background upload(s)."
                }
            }
        }
        #endif
    }

    private func reschedulePendingBackgroundOutboxUploadsAfterReceiverChange() {
        mailboxDeliveryDiagnosticLines = []
        guard terminalPayloadActionAdmissionIsOpen,
              automaticSyncReady,
              directOutboxTransferRequestCount == 0 else { return }
        #if os(iOS)
        startBackgroundOutboxScheduling(cancelExistingUploads: true)
        #endif
    }

    #if os(iOS)
    private func startBackgroundOutboxScheduling(cancelExistingUploads: Bool) {
        guard terminalPayloadActionAdmissionIsOpen,
              directOutboxTransferRequestCount == 0 else { return }
        if !cancelExistingUploads, backgroundOutboxSchedulingTask != nil {
            return
        }
        let previousTask = backgroundOutboxSchedulingTask
        previousTask?.cancel()
        let schedulingID = UUID()
        let expectedGeneration = settingsStore.receiverSettingsGenerationToken
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.finishBackgroundOutboxScheduling(id: schedulingID) }
            if let previousTask {
                await previousTask.value
            }
            guard !Task.isCancelled,
                  self.terminalPayloadActionAdmissionIsOpen else { return }
            var cancellationResult = BackgroundUploadCancellationResult(
                cancelledCount: 0,
                fullyFinalized: true
            )
            var legacyCancellationResult = BackgroundUploadCancellationResult(
                cancelledCount: 0,
                fullyFinalized: true
            )
            if cancelExistingUploads {
                cancellationResult = await BackgroundURLSessionOutboxUploader.shared.cancelPendingUploads()
                legacyCancellationResult = await BackgroundURLSessionOutboxUploader.shared
                    .cancelInheritedLegacyUploads()
            }
            guard !Task.isCancelled,
                  cancellationResult.fullyFinalized,
                  legacyCancellationResult.fullyFinalized else {
                self.backgroundSyncStatus = "Previous background upload cancellation is still finalizing; reschedule remains blocked."
                return
            }
            await self.schedulePendingBackgroundOutboxUploadsNow(
                expectedGeneration: expectedGeneration
            )
            let cancelledCount = cancellationResult.cancelledCount
                + legacyCancellationResult.cancelledCount
            if cancelledCount > 0 {
                self.backgroundSyncStatus += " Cancelled \(cancelledCount) previous background upload task(s) tied to older connection settings."
            }
        }
        backgroundOutboxSchedulingID = schedulingID
        backgroundOutboxSchedulingTask = task
    }

    private func finishBackgroundOutboxScheduling(id: UUID) {
        // A replaced or terminally cancelled scheduler still finishes its own waiters.
        for waiter in backgroundOutboxSchedulingWaiters.values where waiter.schedulingID == id {
            waiter.completion.finish()
        }
        guard backgroundOutboxSchedulingID == id else { return }
        backgroundOutboxSchedulingTask = nil
        backgroundOutboxSchedulingID = nil
    }

    private func cancelBackgroundOutboxSchedulingIfNeeded() async {
        guard let task = backgroundOutboxSchedulingTask else { return }
        backgroundOutboxSchedulingTask = nil
        backgroundOutboxSchedulingID = nil
        task.cancel()
        await task.value
    }

    #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
    var beforeDirectSchedulingSnapshot: (() -> Void)?
    #endif

    private func schedulePendingBackgroundOutboxUploadsNow(
        expectedGeneration: String
    ) async {
        guard terminalPayloadActionAdmissionIsOpen,
              automaticSyncReady,
              directOutboxTransferRequestCount == 0,
              settingsStore.receiverSettingsGenerationToken == expectedGeneration,
              !Task.isCancelled else {
            return
        }
        if settingsStore.activeTransport == .mailbox {
            do {
                try requireCurrentConnectionGeneration(expectedGeneration)
                let summary = try await makeProductionMailboxDelivery()
                    .publishPendingFIFOHeadWithOwnership()
                try requireCurrentConnectionGeneration(expectedGeneration)
                refreshPendingOutboxCount()
                backgroundSyncStatus = Self.mailboxBackgroundDeliveryMessage(
                    summary,
                    pendingCount: pendingOutboxCount
                )
                publishMailboxDeliverySummary(
                    summary.diagnosticLine, finalizedItemIDs: summary.finalizedItemIDs,
                    completedOperations: [.publishFIFOHead]
                )
                if summary.terminalCount > 0 {
                    statusIsError = true
                    statusMessage = "Receiver rejected a secure mailbox item. Review the connection before retrying."
                }
            } catch is CancellationError {
                return
            } catch {
                do {
                    try requireCurrentConnectionGeneration(expectedGeneration)
                } catch {
                    return
                }
                refreshPendingOutboxCount()
                let description = describe(error)
                publishMailboxDeliveryFailure(error, generation: expectedGeneration, operation: .publishFIFOHead)
                backgroundSyncStatus = "Encrypted iCloud mailbox delivery failed: \(description)"
            }
            return
        }
        await scheduleDirectUploads(expectedGeneration: expectedGeneration)
    }

    private func scheduleDirectUploads(expectedGeneration: String) async {
        #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        beforeDirectSchedulingSnapshot?()
        #endif
        guard backgroundSyncEnabled, let outbox,
              let scope = try? settingsStore.directUploadSnapshot(), scope.generation == expectedGeneration,
              let url = URL(string: scope.direct.receiverURLString) else { return }
        BackgroundRefreshScheduler.scheduleDirectProcessingIfNeeded(viewModel: self)
        do {
            try Task.checkCancellation()
            let publication: DirectUploadPublication
            if let scheduleDirectBackgroundUploads {
                publication = try await scheduleDirectBackgroundUploads()
                if automaticSyncRuntimeIsReady, automaticSyncConnectionGeneration == expectedGeneration {
                    outbox.noteDirectHandoff(publication.resumed, generation: scope.generation)
                }
            } else {
                publication = try await backgroundUploader.schedulePendingUploads(
                    outbox: outbox,
                    receiverURL: url,
                    bearerToken: scope.direct.bearerToken,
                    receiverGeneration: scope.generation,
                    receiverBindingID: scope.binding,
                    allowCapabilityCheck: { self.hasCapabilityBudget },
                    isUploadAllowed: {
                        self.automaticSyncReady
                            && self.directOutboxTransferRequestCount == 0
                            && self.backgroundSyncEnabled
                            && (try? self.settingsStore.directUploadSnapshot()) == scope
                            && !Task.isCancelled
                    }
                )
            }
            let scheduledCount = publication.resumed.count
            if scheduledCount == 0, let failure = publication.failures.values.first { throw failure }
            refreshPendingOutboxCount()
            if scheduledCount > 0 {
                backgroundSyncStatus = "Scheduled \(scheduledCount) pending outbox upload(s) with background URLSession."
            }
        } catch is CancellationError {
            return
        } catch {
            backgroundSyncStatus = "Background outbox upload scheduling failed: \(describe(error))"
        }
    }
    #endif

    func noteBackgroundRefreshScheduled(earliestBeginDate: Date) {
        guard terminalPayloadActionAdmissionIsOpen else { return }
        let earliest = Self.backgroundDateFormatter.string(from: earliestBeginDate)
        let runtime = Self.backgroundRuntimeSummary()
        backgroundSyncStore.recordTaskSchedule(
            at: Date(),
            status: "submitted",
            summary: "BGAppRefreshTask submitted, earliestBeginDate=\(earliest); \(runtime)."
        )
        backgroundSyncStatus = "Next background refresh request submitted for no earlier than \(earliest)."
    }

    func noteBackgroundRefreshSchedulingSkipped() {
        guard terminalPayloadActionAdmissionIsOpen else { return }
        if backgroundSyncEnabled {
            let runtime = Self.backgroundRuntimeSummary()
            backgroundSyncStore.recordTaskSchedule(
                at: Date(),
                status: "skipped",
                summary: "BGAppRefreshTask scheduling skipped because receiver settings are incomplete; \(runtime)."
            )
            backgroundSyncStatus = "Background refresh scheduling skipped until receiver settings are complete."
        }
    }

    func noteBackgroundRefreshScheduleFailed(_ error: Error) {
        guard terminalPayloadActionAdmissionIsOpen else { return }
        let runtime = Self.backgroundRuntimeSummary()
        backgroundSyncStore.recordTaskSchedule(
            at: Date(),
            status: "failed",
            summary: "BGAppRefreshTask submit failed: \(describe(error)); \(runtime)."
        )
        backgroundSyncStatus = "Background refresh scheduling failed: \(describe(error))"
    }

    func noteBackgroundRefreshHandlerStarted(source: String) {
        guard terminalPayloadActionAdmissionIsOpen else { return }
        if source == "healthkit_observer",
           let wake = backgroundSyncStore.lastWakeEvent,
           wake.source == source,
           wake.summary.hasPrefix("HealthKit observer closure entered;") {
            return
        }
        backgroundSyncStore.recordWakeEvent(
            at: Date(),
            source: source,
            summary: "Background handler entered from \(source); \(Self.backgroundRuntimeSummary())."
        )
    }

    func runForegroundMailboxReconciliationIfNeeded() {
        foregroundMailboxSceneIsActive = true
        guard
            !Task.isCancelled,
            terminalPayloadActionAdmissionIsOpen,
            automaticSyncEnablePrerequisitesReady,
            backgroundSyncRequestedEnabled,
            settingsStore.activeTransport == .mailbox,
            !foregroundMailboxOpportunityConsumed
        else {
            return
        }
        guard foregroundCatchUpTask == nil else {
            return
        }
        foregroundMailboxOpportunityConsumed = true
        let expectedGeneration = settingsStore.receiverSettingsGenerationToken
        foregroundCatchUpTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.reconcileForegroundMailboxDelivery(
                expectedGeneration: expectedGeneration
            )
            self.foregroundCatchUpTask = nil
            if self.foregroundMailboxSceneIsActive,
               !self.foregroundMailboxOpportunityConsumed {
                self.runForegroundMailboxReconciliationIfNeeded()
            }
        }
    }

    func noteSceneLeftActive() {
        #if os(iOS)
        inlineTransfer?.cancel()
        if manualDirectForeground != nil { manualDirectForeground = false }
        manualUploadWaiter?.finish()
        if directOpportunity != nil, !leftForeground {
            leftForeground = true
            // This notification can run while the next HealthKit query is
            // suspended. Seal on this actor before giving up execution.
            do {
                try drainForegroundPack?()
                if let handoff = automaticDirectHandoff {
                    transitionHandoff = Task { await handoff() }
                }
            } catch {
                if let owner = automaticDirectOwner { trackedSyncTasks[owner]?.cancel() }
            }
        }
        #endif
        foregroundMailboxSceneIsActive = false
        foregroundMailboxOpportunityConsumed = false
    }

    func waitForBootstrapAndForegroundWork() async {
        await bootstrapTask?.value
        await backgroundOutboxSchedulingTask?.value
        await foregroundCatchUpTask?.value
    }

    #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
    func waitForAutomaticSyncPreferenceWorkForTesting() async {
        let preferenceTask = automaticSyncPreferenceTask
        await preferenceTask?.value
    }
    #endif

    func waitForAutomaticSyncDisableCleanup() async {
        _ = await automaticSyncDisableCleanupTask?.value
    }

    private func reconcileForegroundMailboxDelivery(
        expectedGeneration: String
    ) async {
        do {
            try requireCurrentConnectionGeneration(expectedGeneration)
            let result = await reconcileMailboxDeliveryIfNeeded(
                at: .beforePayloadGeneration
            )
            try requireCurrentConnectionGeneration(expectedGeneration)
            switch result {
            case .completed, .terminalHold:
                return
            case .failed:
                return
            case .cancelled:
                return
            }
        } catch is CancellationError {
            return
        } catch {
            do {
                try requireCurrentConnectionGeneration(expectedGeneration)
            } catch {
                return
            }
            backgroundSyncStatus = publishMailboxDeliveryFailure(error, generation: expectedGeneration)
        }
    }

    private func reconcileMailboxDeliveryIfNeeded(
        at point: AutomaticSyncMailboxReconciliationPoint
    ) async -> AutomaticSyncMailboxReconciliationResult {
        guard let requestedPhase = AutomaticSyncBackgroundOpportunityPolicy.deliveryPhase(
            usesMailboxTransport: settingsStore.activeTransport == .mailbox,
            at: point
        ) else {
            return .completed(pendingCount: pendingOutboxCount)
        }
        let expectedGeneration = settingsStore.receiverSettingsGenerationToken
        let acceptanceTarget = try? capturePayloadDeliveryTarget()
        let deliveryOutbox = outbox
        var finalizedOwner: OutboxDeliveryOwnershipV1?
        defer {
            recordNewMailboxFinalization(finalizedOwner, for: acceptanceTarget, outbox: deliveryOutbox)
        }
        var operation: MailboxDeliveryOperation = requestedPhase == .publishFIFOHead
            ? .publishFIFOHead : .selectFIFOHeadPhase
        var completedOperations: Set<MailboxDeliveryOperation> = []
        do {
            try Task.checkCancellation()
            try requireCurrentConnectionGeneration(expectedGeneration)
            let delivery = try makeProductionMailboxDelivery()
            let startingCheckpoint = backgroundSyncStore.mailboxAckScanCheckpoint(receiverGeneration: expectedGeneration)
            let summary: ProductionMailboxBackgroundDeliverySummary
            switch requestedPhase {
            case .publishFIFOHead:
                summary = try await delivery.publishPendingFIFOHeadWithOwnership()
            case .advanceOrReconcileFIFOHead:
                let pendingPhase = try await delivery.pendingFIFOHeadBackgroundPhase()
                completedOperations.insert(.selectFIFOHeadPhase)
                switch pendingPhase {
                case .reconcileFIFOHeadAcknowledgment:
                    operation = .reconcileFIFOHeadAcknowledgment
                    summary = try await delivery.reconcilePendingFIFOHeadAcknowledgment(
                        afterAcknowledgmentCheckpoint: startingCheckpoint
                    ) { finalizedOwner = $0 }
                case .none, .publishFIFOHead:
                    operation = .publishFIFOHead
                    summary = try await delivery.publishPendingFIFOHeadWithOwnership()
                }
            }
            try requireCurrentConnectionGeneration(expectedGeneration)
            completedOperations.insert(operation)
            if requestedPhase == .advanceOrReconcileFIFOHead,
               let write = mailboxCheckpointWrite(
                   startingCheckpoint: startingCheckpoint,
                   nextCheckpoint: summary.nextAcknowledgmentCheckpoint,
                   generation: expectedGeneration
               ) {
                do {
                    try backgroundSyncStore.persistMailboxAckScanCheckpoint(
                        write.checkpoint, receiverGeneration: expectedGeneration
                    )
                    completedOperations.insert(.persistScanCheckpoint)
                } catch {
                    // Item finalization and scan completion still happened even though this write failed.
                    publishMailboxDeliverySummary(
                        summary.diagnosticLine, finalizedItemIDs: summary.finalizedItemIDs,
                        completedOperations: completedOperations
                    )
                    throw write
                }
            }
            refreshPendingOutboxCount()
            backgroundSyncStatus = Self.mailboxBackgroundDeliveryMessage(
                summary,
                pendingCount: pendingOutboxCount
            )
            publishMailboxDeliverySummary(
                summary.diagnosticLine, finalizedItemIDs: summary.finalizedItemIDs,
                completedOperations: completedOperations
            )
            if summary.terminalCount > 0 {
                statusIsError = true
                statusMessage = "Receiver rejected a secure mailbox item. Review the connection before retrying."
            }
            return summary.terminalCount > 0
                ? .terminalHold(pendingCount: pendingOutboxCount)
                : .completed(pendingCount: pendingOutboxCount)
        } catch is CancellationError {
            return .cancelled
        } catch {
            do {
                try requireCurrentConnectionGeneration(expectedGeneration)
            } catch {
                if settingsStore.receiverSettingsGenerationToken != expectedGeneration {
                    finalizedOwner = nil
                }
                return .cancelled
            }
            refreshPendingOutboxCount()
            publishMailboxDeliveryFailure(
                error, generation: expectedGeneration, operation: operation, completedOperations: completedOperations
            )
            backgroundSyncStatus = "Encrypted iCloud mailbox reconciliation failed: \(describe(error))"
            return .failed
        }
    }

    func performAutomaticSyncOpportunity(
        opportunity: AutomaticSyncEngine.Opportunity,
        processPendingTypes: @escaping AutomaticSyncEngine.ProcessPendingTypes
    ) async -> AutomaticSyncDiagnosticDraft {
        #if os(iOS)
        directOpportunity = opportunity
        leftForeground = requiresHandoff
        activeLaunch = opportunity.reason == .launchCatchUp && !leftForeground
        defer { directOpportunity = nil; leftForeground = false; activeLaunch = false }
        #endif
        backgroundSyncStatus = "Processing durable Apple Health changes."
        if case .observer(let typeCode) = opportunity.reason {
            let diagnosticRunID = opportunity.diagnosticRunID
            self.noteBackgroundRefreshHandlerStarted(source: "healthkit_observer")
            return await ownBackgroundRefreshOpportunity(
                reason: .observer(typeCode: typeCode),
                diagnosticRunID: diagnosticRunID,
                bootstrapBeforeRun: opportunity.bootstrapBeforeRun,
                processPendingTypes: processPendingTypes
            )
        }
        return await ownBackgroundRefreshOpportunity(
            reason: opportunity.reason,
            diagnosticRunID: opportunity.diagnosticRunID,
            bootstrapBeforeRun: opportunity.bootstrapBeforeRun,
            processPendingTypes: processPendingTypes
        )
    }

    private func ownBackgroundRefreshOpportunity(
        reason: AutomaticSyncReason,
        diagnosticRunID: UUID,
        bootstrapBeforeRun: Bool,
        processPendingTypes: @escaping AutomaticSyncEngine.ProcessPendingTypes
    ) async -> AutomaticSyncDiagnosticDraft {
        guard terminalPayloadActionAdmissionIsOpen || bootstrapBeforeRun else {
            return recordUnavailableAutomaticSyncDiagnostic(
                reason: reason,
                runID: diagnosticRunID
            )
        }
        let diagnostic = AutomaticSyncDiagnosticDraft(
            reason: reason,
            runID: diagnosticRunID
        )
        diagnostic.noteObserverAcknowledged()
        let expectedGeneration = settingsStore.receiverSettingsGenerationToken
        let taskID = UUID()
        let task = automaticSyncDiagnosticStore.trackedTask { [weak self] in
            guard let self else { return }
            #if os(iOS)
            self.automaticDirectOwner = taskID
            defer { self.automaticDirectOwner = nil }
            #endif
            await self.performBackgroundRefreshSync(
                reason: reason,
                diagnostic: diagnostic,
                bootstrapBeforeRun: bootstrapBeforeRun,
                capturedGeneration: expectedGeneration,
                processPendingTypes: processPendingTypes
            )
        }
        trackedSyncTasks[taskID] = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        trackedSyncTasks.removeValue(forKey: taskID)
        // The transfer gate is released. Even a failed run can leave an ACK
        // journal with no payload or a retained file with no new enqueue.
        if !bootstrapBeforeRun && reason != .directProcessing {
            BackgroundRefreshScheduler.scheduleDirectProcessingIfNeeded(viewModel: self, expectedGeneration: expectedGeneration)
        }
        return diagnostic
    }

    @discardableResult
    private func recordUnavailableAutomaticSyncDiagnostic(
        reason: AutomaticSyncReason,
        runID: UUID = UUID(),
        durableStateUnavailable: Bool = false
    ) -> AutomaticSyncDiagnosticDraft {
        let diagnostic = AutomaticSyncDiagnosticDraft(
            reason: reason,
            runID: runID
        )
        if durableStateUnavailable {
            diagnostic.noteDurableStateUnavailable()
        } else {
            diagnostic.notePrerequisitesUnavailable()
        }
        noteAutomaticSyncPending(diagnostic, initial: true, fallbackTypeCodes: reason.observerTypeCodes)
        if !diagnostic.defersPersistenceUntilObserverAcknowledgement {
            guard automaticSyncDiagnosticStore.recordFinal(diagnostic.record) else {
                automaticSyncLaneDiagnosticLine =
                    "Automatic-sync diagnostic state is unavailable; sync remains fail-open."
                return diagnostic
            }
            publishDiagnostic(diagnostic.record)
        }
        return diagnostic
    }

    private func noteAutomaticSyncPending(
        _ diagnostic: AutomaticSyncDiagnosticDraft, initial: Bool, fallbackTypeCodes: [String] = []
    ) {
        let typeCodes: [String]
        do {
            typeCodes = Array(try backgroundSyncStore.loadPendingObserverTypeCodeGenerations().keys) + fallbackTypeCodes
        } catch {
            // Diagnostic readback cannot change scheduling or lose already known work.
            typeCodes = fallbackTypeCodes
            hasTransientPrivateStorageFailure = true
        }
        if diagnostic.defersPersistenceUntilObserverAcknowledgement {
            if initial {
                diagnostic.notePendingForDeferredPersistence(typeCodes: typeCodes)
            } else {
                diagnostic.noteCompletionForDeferredPersistence(
                    diagnostic.record.runOutcome,
                    remainingPendingTypeCodes: typeCodes
                )
            }
        } else {
            let pending = automaticSyncDiagnosticStore.pendingSnapshot(
                pendingTypeCodes: typeCodes
            )
            if initial {
                diagnostic.notePending(pending)
            } else {
                diagnostic.noteCompletion(
                    diagnostic.record.runOutcome,
                    remainingPendingSnapshot: pending
                )
            }
        }
    }

    private func persistAcceptedAutomaticSyncDiagnostic(
        _ diagnostic: AutomaticSyncDiagnosticDraft
    ) {
        guard automaticSyncDiagnosticStore.recordAccepted(diagnostic.record) else {
            automaticSyncLaneDiagnosticLine =
                "Automatic-sync diagnostic checkpoint is unavailable; sync continued."
            return
        }
        publishDiagnostic(diagnostic.record)
    }

    @discardableResult
    private func recordBackgroundSyncRunIfAllowed(
        startedAt: Date,
        finishedAt: Date?,
        succeeded: Bool,
        summary: String,
        outcome: BackgroundSyncRunOutcome = .completed
    ) -> Bool {
        do {
            try backgroundSyncStore.recordRunLifecycle(
                startedAt: startedAt,
                finishedAt: finishedAt,
                outcome: outcome,
                succeeded: succeeded,
                summary: summary
            )
            return true
        } catch {
            hasTransientPrivateStorageFailure = true
            return false
        }
    }

    private func directHighWater() throws -> Bool {
        guard let outbox else { throw CompanionPrivateStorageError.outboxUnavailable }
        let items = try outbox.pendingItems()
        let staged = directPacker?.files ?? []
        guard let scope = try settingsStore.directUploadSnapshot() else { throw CancellationError() }
        let rejected = try outbox.rejectedDirectPredecessors(generation: scope.generation)
        var blockedSequences = Set<String>()
        var count = staged.count
        var bytes = staged.reduce(0) { $0 + $1.payload.count }
        var heldCount = 0
        var heldBytes = 0
        if AutomaticReadPlan.highWater(files: count, bytes: bytes) { return true }
        for item in items {
            guard let size = try item.fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize else { return true }
            if item.receiverIdentity == scope.binding, let predecessor = rejected[item.id] {
                // Exempt at most four physical files and 8 MB. Charge every
                // excess byte, but a blocked tail has only one possible head,
                // even if a single atomic read produced eight or more pieces.
                if heldCount < 4, size <= 8_000_000 - heldBytes {
                    heldCount += 1
                    heldBytes += size
                    continue
                }
                if blockedSequences.insert(predecessor).inserted { count += 1 }
            } else {
                count += 1
            }
            bytes += size
            if AutomaticReadPlan.highWater(files: count, bytes: bytes) { return true }
        }
        return false
    }

    private func projectionPriorities(_ pending: [String: Int]) throws -> [String: AutomaticReadPriority] {
        guard let outbox, let binding = settingsStore.receiverBindingID else { return [:] }
        return try outbox.projectionProbePriorities(
            receiverBindingID: binding, sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey,
            pending: pending, history: healthHistoryDepthStore.historyDepth, now: directRetryNow(),
            calendar: .current, unlockedAt: protectedDataUnlockedAt
        )
    }

    func selectAutomaticReads(_ continuation: [String], pending: [String: Int]) throws -> [String] {
        guard protectedDataAvailable() else { return [] }
        guard automaticDirectPendingTypes != nil, let outbox else { return continuation }
        var priorities = try backgroundSyncStore.speculativeReads(pending)
        priorities.merge(try projectionPriorities(pending)) { _, current in current }
        // A post-ACK reentry is part of the same opportunity. It may resolve a
        // dependency but must never refill the speculative budget.
        let deadlines = backgroundSyncStore.readDeadlines(pending, now: directRetryNow())
        let candidates = continuation.filter { type in
            guard deadlines[type] == nil else { return false }
            guard let reentry = automaticDirectReentryTypes else { return true }
            if type == "steps", let acknowledged = automaticDirectRawStepsGeneration,
               let live = pending[type], live < acknowledged { return false }
            return reentry.contains(type) && (priorities[type] != .probe || selectedProbes?.contains(type) == true)
        }
        let highWater = try directHighWater()
        let plan = AutomaticReadPlan(continuation: candidates, priorities: priorities, highWater: highWater)
        if selectedProbes == nil {
            stages(.pending, Set(pending.keys))
            stages(.waiting, plan.waitingForCoverage.union(deadlines.keys))
            stages(.dependency, Set(candidates).intersection(automaticDirectPendingTypes ?? []))
            stages(highWater ? .pressure : .budget, Set(candidates).subtracting(plan.ordered).subtracting(plan.waitingForCoverage))
            selectedProbes = plan.probes
            let deferred = requiresHandoff ? Set(plan.ordered)
                : Set(plan.ordered.filter { NutritionCompatibility.isNutrition($0) || $0 == "steps" })
            deferredTurnCandidates = highWater && requiresHandoff ? nil
                : deferred.union(plan.probes).subtracting(automaticDirectPendingTypes ?? [])
            reservedDirectTurn = deferredTurnCandidates.flatMap {
                backgroundSyncStore.reserveDeferredTurn(plan.ordered, eligible: $0, charge: false)
            }
            outbox.automaticSyncDiagnosticDraft?.noteSelection(
                plan, highWater: highWater, held: automaticDirectPendingTypes ?? []
            )
        }
        // Only unread lanes and explicit dependencies can reenter this launch.
        // A successful ACK alone must never repeat an already attempted read.
        if activeLaunch { automaticDirectDeferredTypes.formUnion(plan.ordered) }
        var ordered = plan.ordered
        if let reservedDirectTurn, ordered.contains(reservedDirectTurn) {
            ordered = [reservedDirectTurn] + ordered.filter { $0 != reservedDirectTurn }
        }
        guard requiresHandoff else { return ordered }
        // A single read may consume all remaining files. Give an aged
        // dependency the first available slot before any such read starts.
        // Fresh discovery still yields to independent work.
        func priority(_ type: String) -> Int {
            if type == reservedDirectTurn { return 0 }
            if NutritionCompatibility.isNutrition(type) { return 4 }
            if plan.probes.contains(type) { return 3 }
            return type != "steps" && usesDailyActivityProjection(type) ? 2 : 1
        }
        ordered.sort { priority($0) < priority($1) }
        // Rotate only within the positions available to projection lanes.
        let daily = Set(ordered.filter { usesDailyActivityProjection($0) }).subtracting(automaticDirectPendingTypes ?? [])
        backgroundSyncStore.prioritizeMissedDailyTurns(in: &ordered, eligible: daily)
        return ordered
    }

    func processAutomaticSyncType(
        _ typeCode: String,
        pendingGenerations: [String: Int]
    ) async -> AutomaticSyncTypeResult {
        guard protectedDataAvailable() else { return .protectedDataUnavailable }
        automaticReadPhase = .idle
        defer { automaticReadPhase = .idle }
        if selectedProbes?.contains(typeCode) == true,
           (try? directHighWater()) != false, let generation = pendingGenerations[typeCode] {
            return .deferredCovering([typeCode: generation])
        }
        if activeLaunch { automaticDirectDeferredTypes.remove(typeCode) }
        if directPacker != nil { collectingGenerations = pendingGenerations }
        let scope = automaticSyncConnectionGeneration
        stage(.selected, typeCode)
        let result = await collectAutomaticSyncType(typeCode, pendingGenerations: pendingGenerations)
        if result.query == .failed { stage(.queryFailed, typeCode) }
        if readInterruptedByProtection {
            stage(.locked, typeCode)
            return .protectedDataUnavailable
        }
        #if os(iOS)
        _ = await automaticDirectHandoff?()
        #endif
        guard scope == automaticSyncConnectionGeneration else { return .blocked }
        if Task.isCancelled {
            return automaticReadPhase == .started ? .interruptedRead : .blocked
        }
        if let deferredTurnCandidates {
            _ = backgroundSyncStore.reserveDeferredTurn([], eligible: deferredTurnCandidates)
            self.deferredTurnCandidates = nil
        }
        // An attempted limited-window lane goes to the back even if it is
        // still waiting on raw progress. Foreground reentry keeps its turn.
        if requiresHandoff { backgroundSyncStore.finishDeferredTurn(typeCode) }
        return result
    }

    private func collectAutomaticSyncType(
        _ typeCode: String,
        pendingGenerations: [String: Int]
    ) async -> AutomaticSyncTypeResult {
        guard !Task.isCancelled,
              terminalPayloadActionAdmissionIsOpen,
              automaticSyncReady,
              backgroundSyncEnabled else {
            return .blocked
        }
        guard let generation = pendingGenerations[typeCode] else {
            return .noPayload
        }
        let exactGeneration = [typeCode: generation]
        // Manual reads use the serial FIFO. Until the receipt is resolved,
        // preserve observer debt and let Sync Now drain independent sealed files.
        if manualDirectPrepass && manualDirectReceiptHeld {
            return .deferredCovering(exactGeneration)
        }
        let runtimeEligibleTypeCodes = Set(automaticSyncSelectedEligibleTypeCodes())
        let plannedRetirementGenerations: [String: Int]
        if usesMailboxTransport, runtimeEligibleTypeCodes.contains(typeCode),
           typeCode != HealthBridgeHealthType.steps.typeCode,
           HealthBridgeBackgroundSync.dailyActivityTypeCodes.contains(typeCode) {
            plannedRetirementGenerations = pendingGenerations.filter {
                runtimeEligibleTypeCodes.contains($0.key)
                    && HealthBridgeBackgroundSync.dailyActivityTypeCodes.contains($0.key)
                    && $0.key != HealthBridgeHealthType.steps.typeCode
            }
        } else {
            plannedRetirementGenerations = exactGeneration
        }
        var retirementGenerations = plannedRetirementGenerations
        var generationsClearedWithoutCollection: [String: Int] = [:]
        guard let outbox else { return .blocked }
        let usesMailbox = settingsStore.activeTransport == .mailbox
        let isRuntimeEligible: Bool
        do {
            if typeCode == HealthBridgeHealthType.sleepAnalysis.typeCode,
               try sleepFinalizationHold(in: outbox)?.reason == .proofMissing {
                return .deferredCovering(exactGeneration)
            }
            if let reentryTypes = automaticDirectReentryTypes, !reentryTypes.contains(typeCode) {
                return .deferredCovering(exactGeneration)
            }
            #if !HEALTH_BRIDGE_MAILBOX_QA
            outbox.automaticSyncDiagnosticDraft?.noteAttempt(typeCode: typeCode)
            #endif
            isRuntimeEligible = runtimeEligibleTypeCodes.contains(typeCode)
            if let pendingTypes = automaticDirectPendingTypes, pendingTypes.contains(typeCode) {
                return deferAutomaticDirectTypes(exactGeneration)
            }
            if usesMailbox {
                let heldTypeCodes = try automaticMailboxHeldTypeCodes(
                    Set(retirementGenerations.keys), in: outbox
                )
                retirementGenerations = retirementGenerations.filter {
                    !heldTypeCodes.contains($0.key)
                }
                generationsClearedWithoutCollection = retirementGenerations.filter {
                    !runtimeEligibleTypeCodes.contains($0.key)
                }
                retirementGenerations = retirementGenerations.filter {
                    runtimeEligibleTypeCodes.contains($0.key)
                }
                if retirementGenerations.isEmpty {
                    if !generationsClearedWithoutCollection.isEmpty {
                        return .noPayloadCovering(
                            plannedRetirementGenerations,
                            clearing: generationsClearedWithoutCollection
                        )
                    }
                    return .payloadEnqueuedCovering(plannedRetirementGenerations)
                }
            } else if try outbox.hasPendingGenerationRetirements(plannedRetirementGenerations) {
                return .payloadEnqueued
            }
            if !usesMailbox,
               !isRuntimeEligible,
               try outbox.hasPendingGenerationRetirement(
                   typeCode: typeCode,
                   generation: generation
               ) {
                return .payloadEnqueued
            }
        } catch {
            noteBackgroundAutomaticSyncFailure(
                stage: .store,
                error: error,
                executionMode: .automatic
            )
            return .blocked
        }
        guard usesMailbox || isRuntimeEligible else {
            return .noPayloadCovering(exactGeneration)
        }
        let handledRetirementGenerations = usesMailbox
            ? plannedRetirementGenerations
            : retirementGenerations
        if automaticDirectPendingTypes != nil, NutritionCompatibility.isNutrition(typeCode),
           requiresHandoff ? !hasCapabilityBudget : automaticDirectReentryTypes == nil && typeCode != reservedDirectTurn {
            // Receiver admission is a dependency, not part of independent collection.
            return deferAutomaticDirectTypes(exactGeneration)
        }
        statusIsError = false
        backgroundAutomaticSyncFailure = nil
        backgroundAutomaticSyncQuerySucceeded = false
        backgroundAutomaticSyncUnknownStatistics = false
        #if os(iOS)
        // A later scene exit must not append an earlier foreground pack
        // to the FIFO captured by Sleep across its suspensions.
        if typeCode == HealthBridgeHealthType.sleepAnalysis.typeCode, directPacker?.files.isEmpty == false {
            do { try drainForegroundPack?() } catch {
                noteBackgroundAutomaticSyncFailure(stage: .store, error: error, executionMode: .automatic)
                return .blocked
            }
        }
        #endif
        let pendingBefore = trustedPendingOutboxCount()
        var enqueuedMailboxWork = false
        var sleepPagePending = false
        switch typeCode {
        case HealthBridgeHealthType.steps.typeCode:
            return await processAutomaticStepRepresentations(pendingGeneration: generation)
        case HealthBridgeHealthType.workouts.typeCode:
            _ = await syncAnchoredWorkoutChanges(
                executionMode: .automatic,
                pendingGenerationRetirements: retirementGenerations
            )
        case HealthBridgeHealthType.sleepAnalysis.typeCode:
            let sleepOwner = (
                settingsStore.receiverSettingsGenerationToken, settingsStore.receiverBindingID,
                settingsStore.receiverURLString, bootstrapRetryGeneration,
                backgroundSyncPreferenceGeneration
            )
            _ = await syncRecentSleepSessions(
                executionMode: .automatic,
                pendingGenerationRetirements: retirementGenerations,
                onPagePending: { sleepPagePending = true }
            )
            guard !Task.isCancelled, terminalPayloadActionAdmissionIsOpen,
                  backgroundSyncEnabled,
                  sleepOwner == (
                    settingsStore.receiverSettingsGenerationToken, settingsStore.receiverBindingID,
                    settingsStore.receiverURLString, bootstrapRetryGeneration,
                    backgroundSyncPreferenceGeneration
                  ) else { return .blocked }
        default:
            let groupedDaily = HealthBridgeBackgroundSync.dailyActivityTypeCodes.contains(typeCode)
            let admission = await syncBackgroundAutomaticQuantityMetrics(
                typeCodes: groupedDaily ? retirementGenerations.keys.sorted() : [typeCode],
                historyDepth: groupedDaily ? healthHistoryDepthStore.historyDepth : .lastDays(1),
                pendingGenerationRetirements: retirementGenerations
            )
            switch admission {
            case .directObservation(let observation):
                return observation
            case .enqueuedMailboxWork:
                enqueuedMailboxWork = true
            case .heldForReceiverSupport:
                return .unknownAvailabilityCovering(handledRetirementGenerations)
            case .heldForProgress:
                return .deferredCovering(
                    handledRetirementGenerations,
                    clearing: generationsClearedWithoutCollection
                )
            case .attempted:
                break
            }
        }
        do {
            if typeCode == HealthBridgeHealthType.sleepAnalysis.typeCode,
               try sleepFinalizationHold(in: outbox)?.reason == .proofMissing {
                return .deferredCovering(exactGeneration)
            }
        } catch {
            noteBackgroundAutomaticSyncFailure(
                stage: .store,
                error: error,
                executionMode: .automatic
            )
            return .blocked
        }
        if let failure = backgroundAutomaticSyncFailure {
            if !backgroundAutomaticSyncQuerySucceeded,
               failure.stage == .read,
               failure.category != .cancellation {
                statusIsError = false
                return .retryableReadFailureCovering(handledRetirementGenerations)
            }
            return .blocked
        }
        guard !statusIsError else { return .blocked }
        let pendingAfter = trustedPendingOutboxCount()
        let staged = directPacker?.files.contains { $0.ledger.types.contains(typeCode) } == true
        if automaticDirectPendingTypes != nil, usesDailyActivityProjection(typeCode),
           staged || (pendingAfter ?? 0) > (pendingBefore ?? 0) {
            // Query statistics only after this lane's raw progress has been committed.
            return deferAutomaticDirectTypes(retirementGenerations)
        }
        if staged { return .stagedQuantityCovering(handledRetirementGenerations) }
        do {
            if try outbox.hasPendingGenerationRetirements(retirementGenerations) {
                return .payloadEnqueuedCovering(
                    handledRetirementGenerations,
                    clearing: generationsClearedWithoutCollection
                )
            }
        } catch {
            noteBackgroundAutomaticSyncFailure(
                stage: .store,
                error: error,
                executionMode: .automatic
            )
            return .blocked
        }
        guard let pendingAfter else { return .blocked }
        if enqueuedMailboxWork || pendingAfter > (pendingBefore ?? pendingAfter) {
            return .payloadEnqueuedCovering(
                handledRetirementGenerations,
                clearing: generationsClearedWithoutCollection
            )
        }
        // An inline ACK can drain the queue before we check for another
        // Sleep page. Only the last page covers this generation.
        if sleepPagePending { return .deferredCovering(exactGeneration) }
        if backgroundAutomaticSyncUnknownStatistics {
            return .unknownAvailabilityCovering(handledRetirementGenerations)
        }
        guard backgroundAutomaticSyncQuerySucceeded else { return .blocked }
        let clearedGenerations = retirementGenerations.merging(
            generationsClearedWithoutCollection,
            uniquingKeysWith: { current, _ in current }
        )
        if clearedGenerations == handledRetirementGenerations {
            return .noPayloadCovering(handledRetirementGenerations)
        }
        return .noPayloadCovering(
            handledRetirementGenerations,
            clearing: clearedGenerations
        )
    }

    private enum QuantitySyncOutcome {
        case directObservation(AutomaticSyncTypeResult, hasRecords: Bool)
        case noPayload
        case heldForProgress
        case accepted(hasRecords: Bool)
        case queued(hasRecords: Bool, canProjectBehindRaw: Bool = false)
        case failed

        var hasRecords: Bool {
            switch self {
            case .noPayload, .heldForProgress, .failed: return false
            case .accepted(let hasRecords), .queued(let hasRecords, _),
                 .directObservation(_, let hasRecords): return hasRecords
            }
        }
    }

    private struct MailboxStepsProjectionTurn {
        static let cursorKind = "mailbox_steps_projection_turn"
        static let rawYieldSuffix = "\nraw"

        let store: FileSyncCursorStore
        let scope: ReceiverSyncProgressScope
        let acknowledgedValue: String
        let yieldsToRaw: Bool

        func save(_ value: String) throws {
            try store.saveCursorValue(
                value, receiverBindingID: scope.receiverBindingID,
                sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey, cursorKind: Self.cursorKind
            )
        }
    }

    private func processAutomaticStepRepresentations(
        pendingGeneration: Int
    ) async -> AutomaticSyncTypeResult {
        let expectedGeneration = settingsStore.receiverSettingsGenerationToken
        let dailyGeneration = automaticDirectRawStepsGeneration ?? pendingGeneration
        let pendingGenerationRetirements = [HealthBridgeHealthType.steps.typeCode: dailyGeneration]
        do {
            guard let pendingBeforeRead = trustedPendingOutboxCount() else { return .blocked }
            let mailbox = settingsStore.activeTransport == .mailbox
            if mailbox {
                // The opportunity reconciles the FIFO head before collection. A
                // publication, failed ACK, or unrelated head cannot open this lane.
                guard pendingBeforeRead == 0 else {
                    return .deferredCovering(pendingGenerationRetirements)
                }
            } else if pendingBeforeRead > 0, automaticDirectPendingTypes == nil {
                // Direct collection normally classifies dependencies under its held gate.
                guard let outbox else { return .blocked }
                // Accept queued Steps before selecting its next anchor; leave other lanes alone
                // until this lane has a successful read to deliver.
                let hasQueuedSteps = try outbox.pendingItems().contains { item in
                    let batch = try JSONDecoder().decode(
                        HealthBridgeBatchV1.self,
                        from: Data(contentsOf: item.fileURL)
                    )
                    return batch.healthTypes.contains {
                        $0.typeCode == HealthBridgeHealthType.steps.typeCode
                    }
                }
                if hasQueuedSteps {
                    let flushed = try await flushAutomaticPendingOutbox()
                    try requireCurrentConnectionGeneration(expectedGeneration)
                    guard flushed, !statusIsError, trustedPendingOutboxCount() == 0 else {
                        return .blocked
                    }
                }
            }
            try requireCurrentConnectionGeneration(expectedGeneration)

            let mailboxTurn = mailbox ? try mailboxStepsProjectionTurn() : nil
            let acknowledgedMailboxTurn = mailboxTurn?.yieldsToRaw == false
            if let mailboxTurn, mailboxTurn.yieldsToRaw {
                // Offer raw one attempt. A failed raw read must leave daily eligible;
                // a newly enqueued raw payload still has to clear FIFO before daily can run.
                try mailboxTurn.save(mailboxTurn.acknowledgedValue)
            }
            // A raw ACK from this opportunity covers only the generation that produced it.
            let hasRawTurn = try !mailbox && automaticDirectPendingTypes != nil && outbox?.hasRawStepsTurn(
                binding: settingsStore.receiverBindingID ?? "", connection: expectedGeneration, generation: dailyGeneration
            ) == true
            if dailyGeneration != pendingGeneration {
                // An observer advanced during the raw POST. Only the proven
                // generation owns this daily file and its retirement.
                guard hasRawTurn, dailyGeneration < pendingGeneration else {
                    return .deferredCovering(["steps": pendingGeneration])
                }
                collectingGenerations["steps"] = dailyGeneration
            }
            if !acknowledgedMailboxTurn, !hasRawTurn, automaticDirectRawStepsGeneration != pendingGeneration {
                let raw = await performRecentStepCounts(executionMode: .automatic)
                try requireCurrentConnectionGeneration(expectedGeneration)
                if readInterruptedByProtection, let mailboxTurn, mailboxTurn.yieldsToRaw {
                    try requireCurrentReceiverSyncProgressScope(mailboxTurn.scope)
                    try mailboxTurn.save(mailboxTurn.acknowledgedValue + MailboxStepsProjectionTurn.rawYieldSuffix)
                    return .protectedDataUnavailable
                }
                switch raw {
                case .heldForProgress:
                    return .deferredCovering(pendingGenerationRetirements)
                case .noPayload, .accepted:
                    break
                case .directObservation(let result, _):
                    return result
                case .queued(_, let canProjectBehindRaw):
                    if mailbox { return .payloadEnqueued }
                    guard automaticDirectPendingTypes != nil else { return .blocked }
                    if !canProjectBehindRaw || !canStartDirectRead {
                        automaticDirectRawStepsGeneration = pendingGeneration
                        return deferAutomaticDirectTypes(pendingGenerationRetirements)
                    }
                case .failed:
                    return automaticStepReadFailureResult(pendingGenerationRetirements)
                }
            }

            // Reconcile older deliveries only after this lane reached a successful read.
            // A read failure must not consume another selected lane's pending transition.
            guard let pendingCount = trustedPendingOutboxCount() else { return .blocked }
            if mailbox {
                guard pendingCount == 0 else {
                    return .deferredCovering(pendingGenerationRetirements)
                }
            } else if pendingCount > 0, automaticDirectPendingTypes == nil {
                let flushed = try await flushAutomaticPendingOutbox()
                try requireCurrentConnectionGeneration(expectedGeneration)
                guard flushed, !statusIsError, trustedPendingOutboxCount() == 0 else {
                    return .blocked
                }
            }
            try requireCurrentConnectionGeneration(expectedGeneration)

            if requiresHandoff, limitedDailyLane != nil || !canStartDirectRead {
                return .deferredCovering(pendingGenerationRetirements)
            }
            // The daily retirement follows the raw read. For Direct fallback
            // and background handoff, FIFO ensures the raw payload is accepted first.
            // A priority Mailbox turn repairs acknowledged work but has not read any
            // newly available raw changes, so it cannot retire the pending generation.
            let daily = await performDailyActivityAggregates(
                typeCodes: [HealthBridgeHealthType.steps.typeCode],
                executionMode: .automatic,
                pendingGenerationRetirements: acknowledgedMailboxTurn ? [:] : pendingGenerationRetirements,
                stepsRawAndDailyCoverage: !acknowledgedMailboxTurn
            )
            try requireCurrentConnectionGeneration(expectedGeneration)
            if readInterruptedByProtection { return .protectedDataUnavailable }
            if let mailboxTurn {
                try requireCurrentReceiverSyncProgressScope(mailboxTurn.scope)
                switch daily {
                case .heldForProgress:
                    return .deferredCovering(pendingGenerationRetirements)
                case .noPayload, .accepted, .queued, .directObservation:
                    // Even empty statistics enqueue a durable observation.
                    try mailboxTurn.save("")
                case .failed:
                    try mailboxTurn.save(mailboxTurn.acknowledgedValue + MailboxStepsProjectionTurn.rawYieldSuffix)
                }
            }
            switch daily {
            case .directObservation(let result, _):
                return result
            case .heldForProgress:
                return .deferredCovering(pendingGenerationRetirements)
            case .noPayload:
                return .unknownAvailabilityCovering(pendingGenerationRetirements)
            case .accepted, .queued:
                return .payloadEnqueued
            case .failed:
                return automaticStepReadFailureResult(pendingGenerationRetirements)
            }
        } catch {
            noteBackgroundAutomaticSyncFailure(
                stage: .unknown, error: error, executionMode: .automatic
            )
            return .blocked
        }
    }

    private func mailboxStepsProjectionTurn() throws -> MailboxStepsProjectionTurn? {
        let (store, scope) = try captureReceiverSyncProgressScope()
        let binding = scope.receiverBindingID
        let source = HealthBridgeAppleHealthSource.phone.sourceKey
        guard let turn = try store.cursorValue(
            receiverBindingID: binding, sourceKey: source, cursorKind: MailboxStepsProjectionTurn.cursorKind
        ), !turn.isEmpty else { return nil }
        for kind in [
            StepCountSyncBatchFactory.anchoredCursorKind,
            GenericQuantitySyncBatchFactory.automaticAnchoredCursorKind(for: "steps"),
        ] {
            guard let acknowledged = try store.cursorValue(
                receiverBindingID: binding, sourceKey: source, cursorKind: kind
            ) else { continue }
            let acknowledgedValue = "\(scope.connectionGeneration)\n\(kind)\n\(acknowledged)"
            let yieldsToRaw = turn == acknowledgedValue + MailboxStepsProjectionTurn.rawYieldSuffix
            guard turn == acknowledgedValue || yieldsToRaw else { continue }
            return MailboxStepsProjectionTurn(
                store: store, scope: scope, acknowledgedValue: acknowledgedValue, yieldsToRaw: yieldsToRaw
            )
        }
        return nil
    }

    private func automaticStepReadFailureResult(
        _ pendingGenerations: [String: Int]
    ) -> AutomaticSyncTypeResult {
        if let failure = backgroundAutomaticSyncFailure,
           failure.stage == .read, failure.category != .cancellation {
            statusIsError = false
            return .retryableReadFailureCovering(pendingGenerations)
        }
        return .blocked
    }

    private func performBackgroundRefreshSync(
        reason: AutomaticSyncReason,
        diagnostic: AutomaticSyncDiagnosticDraft,
        bootstrapBeforeRun: Bool = false,
        capturedGeneration: String? = nil,
        processPendingTypes: @escaping AutomaticSyncEngine.ProcessPendingTypes
    ) async {
        let finalization = BackgroundRefreshFinalizationOwner()
        let expectedGeneration = capturedGeneration ?? settingsStore.receiverSettingsGenerationToken
        let startedAt = Date()
        await finalization.run {
            if bootstrapBeforeRun, !Task.isCancelled,
               self.terminalPayloadActionAdmissionIsOpen {
                await self.bootstrap()
            }
            if reason == .directProcessing || bootstrapBeforeRun, !Task.isCancelled {
                self.noteBackgroundRefreshHandlerStarted(source: diagnostic.record.wakeSource.rawValue)
            }
            await self.performBackgroundRefreshWork(
                reason: reason,
                diagnostic: diagnostic,
                expectedGeneration: expectedGeneration,
                processPendingTypes: processPendingTypes
            )
        } finalize: {
            await self.finalizeBackgroundRefresh(
                diagnostic: diagnostic, startedAt: startedAt,
                expectedGeneration: expectedGeneration
            )
        }
    }

    private func finalizeBackgroundRefresh(
        diagnostic: AutomaticSyncDiagnosticDraft,
        startedAt: Date,
        expectedGeneration: String
    ) async {
        if automaticSyncDiagnosticsRevoked {
            diagnostic.noteFailure(.classified(stage: .unknown, isCancellation: true))
            diagnostic.noteCompletion(.interrupted)
            return
        }
        let cancelled = Task.isCancelled || diagnostic.wasCancelled
        if cancelled {
            diagnostic.noteFailure(.classified(stage: .unknown, isCancellation: true))
            let pendingTypeCodes = (try? backgroundSyncStore
                .loadPendingObserverTypeCodeGenerations().keys.sorted()) ?? []
            if diagnostic.defersPersistenceUntilObserverAcknowledgement {
                diagnostic.noteCompletionForDeferredPersistence(
                    .interrupted,
                    remainingPendingTypeCodes: pendingTypeCodes
                )
            } else {
                diagnostic.noteCompletion(
                    .interrupted,
                    remainingPendingSnapshot: automaticSyncDiagnosticStore.pendingSnapshot(
                        pendingTypeCodes: pendingTypeCodes
                    )
                )
            }
            if terminalPayloadActionAdmissionIsOpen,
               settingsStore.receiverSettingsGenerationToken == expectedGeneration {
                recordBackgroundSyncRunIfAllowed(
                    startedAt: startedAt, finishedAt: Date(), succeeded: false,
                    summary: "Background refresh was cancelled or expired; pending work was retained.",
                    outcome: .interrupted
                )
                backgroundSyncStatus = "Background refresh was cancelled or expired; pending work remains eligible."
            }
        }
        noteAutomaticSyncPending(diagnostic, initial: false)
        if !diagnostic.defersPersistenceUntilObserverAcknowledgement {
            if automaticSyncDiagnosticStore.recordFinal(diagnostic.record) {
                publishDiagnostic(diagnostic.record)
            } else {
                automaticSyncLaneDiagnosticLine =
                    "Automatic-sync diagnostic finalization is unavailable; sync remained fail-open."
            }
        }
    }

    private func noteOpportunityTiming(
        _ draft: AutomaticSyncDiagnosticDraft, pendingReads: Int, now: Date
    ) {
        #if os(iOS)
        guard automaticSyncDiagnosticStore.timingEnabled, let items = try? outbox?.pendingItems() else { return }
        let application = UIApplication.shared
        let state: AutomaticSyncOpportunityTiming.AppState
        switch application.applicationState {
        case .active: state = .active
        case .inactive: state = .inactive
        case .background: state = .background
        @unknown default: state = .unknown
        }
        let budget = directApplicationState().remaining
        let oldestFile = items.compactMap { try? $0.fileURL.resourceValues(forKeys: [.creationDateKey]).creationDate }.min()
        refreshBackgroundActivity()
        let active = min(items.count, inFlightCount)
        draft.noteOpportunity(AutomaticSyncOpportunityTiming(
            app: state, protectedDataAvailable: application.isProtectedDataAvailable,
            budgetSeconds: budget >= 0 && budget < 86400 ? UInt32(budget) : nil,
            queued: items.count - active, inFlight: active,
            oldestRead: AutomaticSyncOpportunityTiming.age(try? backgroundSyncStore.oldestPendingRead(), now: now, count: pendingReads),
            oldestSealed: AutomaticSyncOpportunityTiming.age(oldestFile, now: now, count: items.count)
        ))
        #endif
    }

    private func performBackgroundRefreshWork(
        reason: AutomaticSyncReason,
        diagnostic: AutomaticSyncDiagnosticDraft,
        expectedGeneration: String,
        processPendingTypes: @escaping AutomaticSyncEngine.ProcessPendingTypes
    ) async {
        guard protectedDataAvailable(), !automaticSyncDiagnosticsRevoked else { return }
        let startedAt = Date()
        guard !Task.isCancelled,
              settingsStore.receiverSettingsGenerationToken == expectedGeneration else {
            diagnostic.noteFailure(.classified(stage: .unknown, isCancellation: true))
            noteAutomaticSyncPending(
                diagnostic, initial: true, fallbackTypeCodes: reason.observerTypeCodes
            )
            return
        }
        guard terminalPayloadActionAdmissionIsOpen else {
            diagnostic.notePrerequisitesUnavailable()
            noteAutomaticSyncPending(
                diagnostic, initial: true, fallbackTypeCodes: reason.observerTypeCodes
            )
            return
        }
        guard automaticSyncReady else {
            diagnostic.notePrerequisitesUnavailable()
            noteAutomaticSyncPending(
                diagnostic, initial: true, fallbackTypeCodes: reason.observerTypeCodes
            )
            recordBackgroundSyncRunIfAllowed(
                startedAt: startedAt,
                finishedAt: Date(),
                succeeded: false,
                summary: "Background refresh skipped until pairing recovery is complete.",
                outcome: .skipped
            )
            backgroundSyncStatus = "Background refresh skipped until pairing recovery is complete."
            return
        }
        guard backgroundSyncEnabled else {
            diagnostic.notePrerequisitesUnavailable()
            noteAutomaticSyncPending(
                diagnostic, initial: true, fallbackTypeCodes: reason.observerTypeCodes
            )
            recordBackgroundSyncRunIfAllowed(
                startedAt: startedAt,
                finishedAt: Date(),
                succeeded: false,
                summary: "Background refresh skipped because eventual sync is disabled.",
                outcome: .skipped
            )
            backgroundSyncStatus = "Background refresh skipped because eventual sync is disabled."
            return
        }

        guard canSendConnectionTest else {
            diagnostic.notePrerequisitesUnavailable()
            noteAutomaticSyncPending(
                diagnostic, initial: true, fallbackTypeCodes: reason.observerTypeCodes
            )
            recordBackgroundSyncRunIfAllowed(
                startedAt: startedAt,
                finishedAt: Date(),
                succeeded: false,
                summary: "Background refresh skipped because receiver settings are incomplete.",
                outcome: .skipped
            )
            backgroundSyncStatus = "Background refresh skipped because receiver settings are incomplete."
            return
        }

        automaticSyncDiagnosticStore.noteEvent(.trigger)
        selectedProbes = nil
        defer { selectedProbes = nil; deferredTurnCandidates = nil }
        let observerGenerationSnapshot: [String: Int]
        do {
            if !usesMailboxTransport,
               try backgroundSyncStore.hasSleepSuccessor() || sleepManifestStore?.revisionForSync().hasPendingJournal == true,
               let outbox, try sleepFinalizationHold(in: outbox) == nil {
                try backgroundSyncStore.ensureSleepRead()
            }
            retryObserverRecoveryMarker(scope: expectedGeneration)
            try backgroundSyncStore.recoverMissedObserver(
                scope: expectedGeneration, eligible: automaticSyncSelectedEligibleTypeCodes()
            )
            let pendingGenerations = try backgroundSyncStore
                .loadPendingObserverTypeCodeGenerations()
            if try usesMailboxTransport || !directHighWater() {
                try backgroundSyncStore.admitStaleTypes(
                    for: reason,
                    eligible: automaticSyncSelectedEligibleTypeCodes(),
                    pending: pendingGenerations,
                    now: startedAt
                )
            }
            observerGenerationSnapshot = try backgroundSyncStore
                .loadPendingObserverTypeCodeGenerations()
        } catch {
            diagnostic.noteDurableStateUnavailable()
            noteAutomaticSyncPending(diagnostic, initial: true)
            recordBackgroundSyncRunIfAllowed(
                startedAt: startedAt,
                finishedAt: Date(),
                succeeded: false,
                summary: "Background refresh skipped because durable change tracking is unavailable.",
                outcome: .skipped
            )
            hasTransientPrivateStorageFailure = true
            statusIsError = true
            statusMessage = "Background refresh deferred because durable Apple Health change tracking is unreadable: \(describe(error))"
            backgroundSyncStatus = statusMessage
            return
        }
        diagnostic.notePending(automaticSyncDiagnosticStore.pendingSnapshot(
            pendingTypeCodes: Array(observerGenerationSnapshot.keys),
            now: startedAt
        ))
        diagnostic.notePlan(typeCodes: observerGenerationSnapshot.keys.sorted())
        noteOpportunityTiming(diagnostic, pendingReads: observerGenerationSnapshot.count, now: startedAt)
        #if !HEALTH_BRIDGE_MAILBOX_QA
        outbox?.automaticSyncDiagnosticDraft = diagnostic
        defer {
            if outbox?.automaticSyncDiagnosticDraft === diagnostic {
                outbox?.automaticSyncDiagnosticDraft = nil
            }
        }
        #endif
        diagnostic.noteAdmission()
        guard recordBackgroundSyncRunIfAllowed(
            startedAt: startedAt,
            finishedAt: nil,
            succeeded: false,
            summary: "Background refresh accepted.",
            outcome: .accepted
        ) else {
            diagnostic.noteDurableStateUnavailable()
            backgroundSyncStatus = "Background refresh stopped because its start marker could not be persisted."
            return
        }
        diagnostic.noteRunAccepted()
        // ACK-only recovery has no new lane or HTTP response to clear a
        // previous transport error. Start the admitted Direct run clean.
        if !usesMailboxTransport { statusIsError = false }
        if !diagnostic.defersPersistenceUntilObserverAcknowledgement {
            persistAcceptedAutomaticSyncDiagnostic(diagnostic)
        }
        let pendingOutbox = trustedPendingOutboxCount()
        guard let pendingOutbox else {
            diagnostic.noteFailure(.classified(stage: .store, isCancellation: false))
            diagnostic.noteCompletion(.failed)
            return
        }
        // A later successful read or publication cannot undo a failed FIFO phase.
        func noteMailboxResult(_ result: AutomaticSyncMailboxReconciliationResult) {
            switch result {
            case .completed: break
            case .failed, .terminalHold: diagnostic.noteTransportFailure()
            case .cancelled: diagnostic.noteFailure(.classified(stage: .unknown, isCancellation: true))
            }
        }
        if settingsStore.activeTransport == .mailbox,
           pendingOutbox > 0 || pendingMailboxCheckpointWrite != nil
               || currentMailboxDeliveryFailures.contains(where: { $0.itemOwnership != nil }) {
            #if os(iOS)
            if let directOpportunity { automaticSyncRuntime?.deferObservers(directOpportunity.observerIDs) }
            #endif
            noteMailboxResult(await reconcileMailboxDeliveryIfNeeded(at: .beforePayloadGeneration))
        }
        sealedSequences = 0
        sealedFiles = 0
        limitedDailyLane = nil
        inlineRemaining = 24
        inlineDeadline = nil
        defer { inlineDeadline = nil; inlineRemaining = nil }
        var processedAllPending: Bool?
        var collectedNewPayloads = false
        var finishedDirectCollection = false
        var handedOff = false
        do {
            try requireCurrentConnectionGeneration(expectedGeneration)
            if settingsStore.activeTransport == .directHTTP {
                var reentryTypes: Set<String>?
                var acknowledgedRawStepsGeneration: Int?
                // Only an active launch can reopen collection after making
                // upload progress. All other passes retain one dependency retry.
                var retriedDependencies = false
                while !Task.isCancelled {
                    let collection = try await collectAutomaticDirectTypes(
                        processPendingTypes, reentryTypes: reentryTypes,
                        acknowledgedRawStepsGeneration: acknowledgedRawStepsGeneration
                    )
                    collectedNewPayloads = collectedNewPayloads || collection.enqueuedPayloads
                    handedOff = collection.handedOff
                    processedAllPending = try collection.processing.get()
                    // An owned background task must never be cancelled by our inline flush.
                    if handedOff || requiresHandoff { break }
                    reentryTypes = collection.deferredTypes
                    try Task.checkCancellation()
                    try requireCurrentConnectionGeneration(expectedGeneration)
                    guard terminalPayloadActionAdmissionIsOpen, backgroundSyncEnabled else {
                        throw CancellationError()
                    }
                    guard let queued = trustedPendingOutboxCount() else { throw CompanionPrivateStorageError.outboxUnavailable }
                    if queued > 0 {
                        let flushed = try await flushAutomaticPendingOutbox(reschedulePendingUploads: false)
                        try Task.checkCancellation()
                        try requireCurrentConnectionGeneration(expectedGeneration)
                        guard flushed, let remaining = trustedPendingOutboxCount() else { break }
                        if activeLaunch {
                            guard !requiresHandoff, !collection.deferredTypes.isEmpty,
                                  remaining < queued || !retriedDependencies else { break }
                            let next = directProcessingSnapshot()
                            let ready = next.ready.intersection(collection.deferredTypes)
                            guard next.work == .pending, !ready.isEmpty, try !directHighWater() else { break }
                            if remaining >= queued { retriedDependencies = true }
                            acknowledgedRawStepsGeneration = collection.rawStepsGeneration
                            reentryTypes = ready
                            continue
                        }
                        if remaining > 0 || statusIsError {
                            // An unrelated hold cannot consume the reserved daily
                            // turn. Reenter only for a proven raw generation.
                            guard let raw = collection.rawStepsGeneration,
                                  collection.deferredTypes.contains("steps"),
                                  let binding = settingsStore.receiverBindingID,
                                  try outbox?.hasRawStepsTurn(binding: binding, connection: expectedGeneration,
                                                              generation: raw) == true else { break }
                            reentryTypes = ["steps"]
                        }
                        acknowledgedRawStepsGeneration = collection.rawStepsGeneration
                    }
                    if retriedDependencies || collection.deferredTypes.isEmpty { break }
                    retriedDependencies = true
                }
                finishedDirectCollection = true
            } else {
                try await preparePrivateStorageForUploadAdmission()
                processedAllPending = try await processPendingTypes()
                try Task.checkCancellation()
                try requireCurrentConnectionGeneration(expectedGeneration)
                guard terminalPayloadActionAdmissionIsOpen, backgroundSyncEnabled else {
                    throw CancellationError()
                }
                if (trustedPendingOutboxCount() ?? 0) > 0 {
                    noteMailboxResult(await reconcileMailboxDeliveryIfNeeded(at: .afterDurableEnqueue))
                }
            }
        } catch {
            let cancelled = error is CancellationError
            diagnostic.noteFailure(.classified(
                stage: cancelled ? .unknown : .store,
                isCancellation: cancelled
            ))
        }
        if (!handedOff || scheduleDirectBackgroundUploads == nil),
           collectedNewPayloads || (finishedDirectCollection && !statusIsError) || (requiresHandoff && !usesMailboxTransport),
           settingsStore.receiverSettingsGenerationToken == expectedGeneration,
           (trustedPendingOutboxCount() ?? 0) > 0 {
            await schedulePendingBackgroundOutboxUploadsAndWaitIfAllowed()
        }
        guard !automaticSyncDiagnosticsRevoked else { return }
        let remaining: [String: Int]
        do {
            remaining = try backgroundSyncStore.loadPendingObserverTypeCodeGenerations()
        } catch {
            remaining = observerGenerationSnapshot
            privateStorageAdmissionReady = false
            hasTransientPrivateStorageFailure = true
            diagnostic.noteFailure(.classified(stage: .store, isCancellation: false))
        }
        let pendingTypeCodes = remaining.keys.sorted()
        if finishedDirectCollection, !Task.isCancelled {
            switch directProcessingWork {
            case .held(let reason):
                noteDirectHold(reason)
                diagnostic.noteTransportFailure()
            case .unavailable:
                diagnostic.noteFailure(.classified(stage: .store, isCancellation: false))
            case .pending, .empty: break
            }
        }
        diagnostic.preserveOperationalFailure()
        let failed = statusIsError || diagnostic.record.failure != nil
        let incomplete = processedAllPending == false || !pendingTypeCodes.isEmpty
        let waitingForCoverage = !failed && !usesMailboxTransport && !remaining.isEmpty
            && trustedPendingOutboxCount() == 0
            && (try? projectionPriorities(remaining).values.filter { $0 == .waitingForCoverage }.count) == remaining.count
        // A retained generation need not be a failed read. Require evidence of
        // progress so an entirely blocked pass still reports an interruption.
        let partial = incomplete && !failed && !Task.isCancelled && !diagnostic.wasCancelled && reason != .manualSync && (
            collectedNewPayloads || pendingOutboxCount < pendingOutbox
                || observerGenerationSnapshot.keys.contains { remaining[$0] == nil }
                || diagnostic.record.causalChain?.lanes.contains {
                    $0.query == .records || $0.query == .noRecords || $0.delivery == .accepted
                } == true
        )
        let outcome: BackgroundSyncRunOutcome
        if partial { outcome = .partial }
        else if waitingForCoverage { outcome = .waitingForCoverage }
        else if failed || incomplete { outcome = .interrupted }
        else { outcome = .completed }
        let summary: String
        if outcome == .waitingForCoverage {
            summary = "Daily coverage is incomplete. Automatic sync will check again when eligible."
        } else if incomplete {
            summary = "Background refresh deferred with durable work remaining; pending_outbox=\(pendingOutboxCount)."
        } else {
            summary = "Background refresh \(failed ? "finished with errors" : "completed"); pending_outbox=\(pendingOutboxCount)."
        }
        let recorded = recordBackgroundSyncRunIfAllowed(
            startedAt: startedAt,
            finishedAt: Date(),
            succeeded: outcome == .completed || outcome == .partial,
            summary: summary,
            outcome: outcome
        )
        if !recorded {
            diagnostic.noteFailure(.classified(stage: .store, isCancellation: false))
        }
        if !statusIsError, diagnostic.record.failure?.stage == .store {
            statusIsError = true
            statusMessage = "Automatic sync could not finish saving its progress."
        }
        let diagnosticOutcome: AutomaticSyncDiagnosticRunOutcome = (failed || !recorded)
            ? .failed
            : incomplete ? .deferred : .completed
        if diagnostic.defersPersistenceUntilObserverAcknowledgement {
            diagnostic.noteCompletionForDeferredPersistence(
                diagnosticOutcome,
                remainingPendingTypeCodes: pendingTypeCodes
            )
        } else {
            diagnostic.noteCompletion(
                diagnosticOutcome,
                remainingPendingSnapshot: automaticSyncDiagnosticStore.pendingSnapshot(
                    pendingTypeCodes: pendingTypeCodes
                )
            )
        }
        backgroundSyncStatus = recorded ? summary : "Background refresh could not persist its outcome."
    }

    private func noteAutomaticSyncQueryStarted(executionMode: HealthBridgeSyncExecutionMode) throws {
        guard canContinueManualDirect else { throw CancellationError() }
        guard executionMode == .automatic else { return }
        try Task.checkCancellation()
        #if os(iOS)
        guard protectedDataAvailable(), !readInterruptedByProtection else {
            automaticReadPhase = .inaccessible
            outbox?.automaticSyncDiagnosticDraft?.noteLocked()
            throw CancellationError()
        }
        if requiresHandoff, directApplicationState().remaining <= 0.5 { throw CancellationError() }
        #endif
        automaticReadPhase = .started
        outbox?.automaticSyncDiagnosticDraft?.noteQueryStarted()
    }

    private func noteAutomaticSyncQueryResult(
        checkedTypes: [String],
        hasRecords: Bool,
        newestSampleEnd: Date?,
        executionMode: HealthBridgeSyncExecutionMode
    ) {
        guard executionMode == .automatic else { return }
        backgroundAutomaticSyncQuerySucceeded = true
        guard !automaticSyncDiagnosticsRevoked else { return }
        automaticSyncDiagnosticStore.noteEvent(.read)
        stages(hasRecords ? .queryRecords : .queryEmpty, Set(checkedTypes))
        if !Task.isCancelled, automaticSyncRuntimeIsReady {
            backgroundSyncStore.noteSuccessfulCheck(for: checkedTypes)
        }
        guard let diagnostic = outbox?.automaticSyncDiagnosticDraft else { return }
        let completedAt = Date()
        diagnostic.noteQuery(
            hasRecords ? .records : .noRecords,
            newestSampleAge: newestSampleEnd.map { completedAt.timeIntervalSince($0) },
            now: completedAt
        )
        diagnostic.checkpoint(using: automaticSyncDiagnosticStore)
    }

    private func noteBackgroundAutomaticSyncFailure(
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

    private func noteBackgroundAutomaticSyncFailure(
        _ failure: AutomaticSyncDiagnosticFailure,
        executionMode: HealthBridgeSyncExecutionMode
    ) {
        guard executionMode == .automatic else { return }
        backgroundAutomaticSyncFailure = failure
        outbox?.automaticSyncDiagnosticDraft?.noteLaneFailure(failure)
    }

    func requestHealthPermissions() async {
        guard terminalUserActionAdmissionIsOpen else { return }
        defer { activateAutomaticSyncIfReady() }
        do {
            try await withTerminalTransitionRequestGate { [self] in
                await self.performRequestHealthPermissionsWhileHoldingRequestGate()
            }
        } catch {
            return
        }
    }

    private func performRequestHealthPermissionsWhileHoldingRequestGate() async {
        guard !taskUIPublicationIsSuppressed,
              connectionTerminalBarrier.admissionIsOpen else {
            return
        }
        guard !isRequestingHealthPermissions else { return }
        isRequestingHealthPermissions = true
        statusIsError = false
        healthPermissionNoticeIsError = false
        healthPermissionNotice = "Opening Apple Health permissions..."
        defer { isRequestingHealthPermissions = false }

        #if canImport(HealthKit)
        do {
            let requestedTypeCodes = HealthKitReadTypeCatalog.availableTypeCodes(
                forTypeCodes: enabledHealthPermissionTypeCodes
            )
            let authorizer = HealthStoreAuthorizer()
            try await authorizer.requestReadAuthorization(typeCodes: requestedTypeCodes)
            healthPermissionNotice = "Apple Health permission request completed for \(requestedTypeCodes.count) supported types currently available on this iPhone. Only data you allow in Apple Health can sync. Change individual access in Health > profile picture > Privacy > Apps > Health Bridge."
            healthPermissionRequestStore.recordCompletedRequest(
                runtimeTypeCodes: requestedTypeCodes
            )
            healthPermissionsRequested = true
            statusIsError = false
            if backgroundSyncEnabled {
                activateAutomaticSyncIfReady()
            }
        } catch {
            statusIsError = true
            statusMessage = "Apple Health permission failed."
            healthPermissionNoticeIsError = true
            healthPermissionNotice = "Apple Health permission failed: \(Self.userFriendlyErrorMessage(from: describe(error), context: .healthPermission))"
        }
        #else
        statusIsError = true
        statusMessage = "Apple Health is not available on this platform."
        healthPermissionNoticeIsError = true
        healthPermissionNotice = "Apple Health is not available on this platform."
        #endif
    }

    func sendConnectionTestBatch() async {
        do {
            try await runWithExclusiveDirectOutboxTransfer {
                await self.performSendConnectionTestBatch()
            }
        } catch is CancellationError {
            return
        } catch {
            statusIsError = true
            statusMessage = "Connection test could not acquire private storage access: \(describe(error))"
        }
    }

    private func performSendConnectionTestBatch() async {
        guard canSendConnectionTest, !Task.isCancelled else {
            statusIsError = true
            statusMessage = "Connection test stopped because receiver settings are no longer ready."
            return
        }
        guard let target = try? capturePayloadDeliveryTarget() else {
            statusIsError = true
            statusMessage = "Bridge URL is invalid."
            return
        }

        do {
            statusIsError = false
            let uploadedDescription: String
            switch target.route {
            case .directHTTP(let url):
                statusMessage = "Sending receiver test to \(url.absoluteString)..."
                uploadedDescription = "Receiver accepted test batch via \(url.host() ?? url.absoluteString)"
            case .mailbox:
                statusMessage = "Queueing receiver test for encrypted iCloud mailbox publication..."
                uploadedDescription = "Receiver test batch"
            }
            let batch = ConnectionTestBatchFactory.make()
            let data = try encoder.encode(batch)
            let deliveryResult = try await uploadPayloadsWithOutbox([data], to: target)
            try requireCurrentConnectionGeneration(deliveryResult.connectionGeneration)
            try requireCurrentPayloadDeliveryTarget(target)
            let outboxNotice = lastOutboxNotice
            statusIsError = deliveryResult.directUpload == nil && target.route != .mailbox
            statusMessage = deliveryStatusMessage(
                deliveryResult,
                uploadedDescription: uploadedDescription,
                queuedDescription: "Receiver test batch queued behind earlier pending upload(s)",
                outboxNotice: outboxNotice
            )
        } catch {
            statusIsError = true
            statusMessage = "Receiver test failed: \(describe(error))"
        }
    }

    @discardableResult
    func syncRecentStepCounts(
        executionMode: HealthBridgeSyncExecutionMode = .foreground,
        pendingGenerationRetirements: [String: Int] = [:]
    ) async -> Bool {
        let outcome = await performRecentStepCounts(
            executionMode: executionMode,
            pendingGenerationRetirements: pendingGenerationRetirements
        )
        return outcome.hasRecords
    }

    private func performRecentStepCounts(
        executionMode: HealthBridgeSyncExecutionMode,
        pendingGenerationRetirements: [String: Int] = [:]
    ) async -> QuantitySyncOutcome {
        guard let target = try? capturePayloadDeliveryTarget() else {
            noteBackgroundAutomaticSyncFailure(.unknown, executionMode: executionMode)
            statusIsError = true
            statusMessage = "Bridge URL is invalid."
            return .failed
        }

        #if canImport(HealthKit)
        var failureStage = AutomaticSyncDiagnosticFailureStage.read
        do {
            statusIsError = false
            statusMessage = "Reading anchored Step Count changes from HealthKit..."
            if executionMode.shouldRequestReadAuthorization {
                guard canContinueManualDirect else { throw CancellationError() }
                if let requestProjectionReadAuthorization {
                    try await requestProjectionReadAuthorization(["steps"])
                } else {
                    try await HealthStoreAuthorizer().requestReadAuthorization(healthTypes: [.steps])
                }
            }
            let now = Date()
            let calendar = utcCalendar()
            let sourceKey = HealthBridgeAppleHealthSource.phone.sourceKey
            failureStage = .store
            try requireCurrentPayloadDeliveryTarget(target)
            let (cursorStore, progressScope) = try captureReceiverSyncProgressScope()
            let receiverBindingID = progressScope.receiverBindingID
            let hasUploadedStepRecords = coreLaneUploadProofStore.hasUploadedRecords(
                lane: .steps,
                receiverBindingID: receiverBindingID
            )
            let storedAnchorCursorValue = try cursorStore.cursorValue(
                receiverBindingID: receiverBindingID,
                sourceKey: sourceKey,
                cursorKind: StepCountSyncBatchFactory.anchoredCursorKind
            )
            let sharedAnchor = CoreLaneSyncCursorPolicy.effectiveCursorValue(
                storedCursorValue: storedAnchorCursorValue,
                hasUploadedRecords: hasUploadedStepRecords
            )
            let shouldPersistSharedProgress = executionMode.shouldPersistSharedProgress(
                hadUsableCursor: HealthKitAnchoredCursorPolicy.hasUsableCursorValue(
                    sharedAnchor
                )
            )
            // Both routes finalize this bounded checkpoint only after receiver acceptance.
            // It must not establish the wider foreground checkpoint.
            let usesAutomaticFallback = !shouldPersistSharedProgress
            let checkpointKind = usesAutomaticFallback
                ? GenericQuantitySyncBatchFactory.automaticAnchoredCursorKind(for: "steps")
                : StepCountSyncBatchFactory.anchoredCursorKind
            let anchorCursorValue = usesAutomaticFallback ? try cursorStore.cursorValue(
                receiverBindingID: receiverBindingID, sourceKey: sourceKey, cursorKind: checkpointKind
            ) : sharedAnchor
            let hasAnchorProgress = usesAutomaticFallback
                ? HealthKitAnchoredCursorPolicy.hasUsableCursorValue(anchorCursorValue)
                : hasUploadedStepRecords
            let storedBootstrapStartValue = try cursorStore.cursorValue(
                receiverBindingID: receiverBindingID,
                sourceKey: sourceKey,
                cursorKind: AnchoredStepSyncPolicy.bootstrapStartCursorKind
            )
            let queryPlan = AnchoredStepSyncPolicy.queryPlan(
                anchorCursorValue: anchorCursorValue,
                storedBootstrapStartValue: storedBootstrapStartValue,
                bootstrapLookbackDays: executionMode.cursorlessFallbackDays ?? AnchoredStepSyncPolicy.bootstrapLookbackDays,
                clampStoredBootstrapToLookback: executionMode == .automatic,
                now: now,
                calendar: calendar
            )
            if shouldPersistSharedProgress, let bootstrapStart = queryPlan.bootstrapStartToPersist {
                failureStage = .store
                try cursorStore.saveCursorValue(
                    HealthBridgeUTCFormatter.string(from: bootstrapStart),
                    receiverBindingID: receiverBindingID,
                    sourceKey: sourceKey,
                    cursorKind: AnchoredStepSyncPolicy.bootstrapStartCursorKind
                )
            }
            guard let outbox else { throw CompanionPrivateStorageError.outboxUnavailable }
            let observationOrder = try outbox.reserveDailyProjectionObservation(
                for: observationOwner(receiverBindingID), directTypes: target.route == .mailbox ? [] : ["steps"]
            )
            failureStage = .read
            try noteAutomaticSyncQueryStarted(executionMode: executionMode)
            let changes: HealthKitAnchoredStepChanges
            if let readAnchoredStepChanges {
                changes = try await readAnchoredStepChanges(
                    anchorCursorValue, queryPlan.queryStart, now
                )
            } else {
                changes = try await HealthKitStepCountReader(calendar: calendar).readAnchoredStepChanges(
                    anchorCursorValue: anchorCursorValue,
                    predicateStart: queryPlan.queryStart,
                    receivedAt: now
                )
            }
            noteAutomaticSyncQueryResult(
                checkedTypes: [HealthBridgeHealthType.steps.typeCode],
                hasRecords: !changes.stepSamples.isEmpty || !changes.deletedStepSamples.isEmpty,
                newestSampleEnd: changes.stepSamples.map(\.end).max(),
                executionMode: executionMode
            )
            try requireCurrentReceiverSyncProgressScope(progressScope)
            try requireCurrentPayloadDeliveryTarget(target)
            let schedulesMailboxProjection = executionMode == .automatic && target.route == .mailbox
            failureStage = .store
            if schedulesMailboxProjection {
                guard try outbox.pendingItems().isEmpty else { return .failed }
            }
            guard !changes.stepSamples.isEmpty
                || !changes.deletedStepSamples.isEmpty
                || HealthKitAnchoredCursorPolicy.hasAdvanced(
                    from: anchorCursorValue,
                    to: changes.anchorCursorValue
                ) else {
                statusIsError = false
                statusMessage = "HealthKit step anchor is unchanged. Nothing sent."
                return .noPayload
            }
            let rawBatch = StepCountSyncBatchFactory.makeAnchoredStepBatch(
                changes: changes,
                generatedAt: now
            )
            let batch = try outbox.prepareProjectionRawBatches(
                [rawBatch], order: observationOrder, receiverBindingID: receiverBindingID,
                typeCode: "steps",
                fallbackStart: healthHistoryDepthStore.historyDepth.lowerBoundDate(now: now)
                    ?? queryPlan.queryStart ?? changes.windowStart,
                end: now, calendar: .current
            )[0]
            let uploadedRecords = !batch.samples.isEmpty

            guard ForegroundSyncUploadPolicy.shouldUpload(batch) else {
                statusIsError = false
                statusMessage = "HealthKit returned no anchored step-count payload. Nothing sent."
                return .noPayload
            }
            guard uploadedRecords || hasAnchorProgress || !changes.deletedStepSamples.isEmpty else {
                statusIsError = false
                statusMessage = "HealthKit returned no readable Step Count records. Step cursor was not advanced so future Health permission changes can backfill history."
                return .noPayload
            }

            let uploadDescription = batch.samples.isEmpty && changes.deletedStepSamples.isEmpty
                ? "step anchor cursor-only sync"
                : "\(batch.samples.count) step add/update(s), \(changes.deletedStepSamples.count) step deletion(s)"
            statusMessage = target.uploadStatus(uploadDescription)
            failureStage = .encoding
            let payloads = try DirectBatchPacker.encodeRawQuantity(batch, byteLimit: target.byteLimit)
            // A valid step superseded by its deletion still needs a daily
            // turn after Mailbox ACK, without proving a shared upload.
            let hasSuppressedMailboxStep = schedulesMailboxProjection && usesAutomaticFallback
                && !rawBatch.supersededSampleIntervals.isEmpty
            let shouldPersistAnchorCursor = CoreLaneSyncCursorPolicy.shouldPersistCursor(
                uploadedRecords: uploadedRecords,
                hasUploadedRecords: hasAnchorProgress
            ) || hasSuppressedMailboxStep
            let cursorCheckpoint = shouldPersistAnchorCursor
                ? FileOutboxCursorCheckpoint(
                    receiverIdentity: receiverBindingID,
                    sourceKey: sourceKey,
                    cursorKind: checkpointKind,
                    cursorValue: changes.anchorCursorValue,
                    coreLaneUploadProof: shouldPersistSharedProgress && uploadedRecords ? .steps : nil
                )
                : nil
            try requireCurrentReceiverSyncProgressScope(progressScope)
            try requireCurrentPayloadDeliveryTarget(target)
            failureStage = .transport
            let deliveryResult = try await uploadPayloadsWithOutbox(
                payloads,
                to: target,
                cursorCheckpoint: cursorCheckpoint,
                executionMode: executionMode,
                pendingGenerationRetirements: pendingGenerationRetirements
            ) {
                guard schedulesMailboxProjection, let cursorCheckpoint,
                      cursorCheckpoint.cursorValue != anchorCursorValue else { return }
                failureStage = .store
                try cursorStore.saveCursorValue(
                    "\(target.generation)\n\(cursorCheckpoint.cursorKind)\n\(cursorCheckpoint.cursorValue)",
                    receiverBindingID: receiverBindingID, sourceKey: sourceKey,
                    cursorKind: MailboxStepsProjectionTurn.cursorKind
                )
            }
            var canProjectBehindRaw = usesAutomaticFallback && target.route != .mailbox
            #if os(iOS)
            // A handed-off upload has no inline ACK pass. Start it immediately,
            // then journal daily coverage behind raw while the collector still
            // owns the FIFO. Only the daily ACK can retire this generation.
            if executionMode == .automatic, target.route != .mailbox,
               deliveryResult.directUpload == nil, await automaticDirectHandoff?() == true {
                canProjectBehindRaw = true
            }
            #endif
            try requireCurrentReceiverSyncProgressScope(
                progressScope,
                deliveryGeneration: deliveryResult.connectionGeneration
            )
            try requireCurrentPayloadDeliveryTarget(target)
            let outboxNotice = lastOutboxNotice
            statusIsError = false
            let resultDescription = batch.samples.isEmpty && changes.deletedStepSamples.isEmpty
                ? "Recorded step anchor cursor"
                : "Synced step changes: added/updated \(batch.samples.count), deleted \(changes.deletedStepSamples.count)"
            statusMessage = deliveryStatusMessage(
                deliveryResult,
                uploadedDescription: resultDescription,
                queuedDescription: "Queued \(uploadDescription) behind earlier pending upload(s)",
                outboxNotice: outboxNotice
            )
            return deliveryResult.directUpload == nil
                ? .queued(
                    hasRecords: uploadedRecords,
                    canProjectBehindRaw: canProjectBehindRaw
                )
                : .accepted(hasRecords: uploadedRecords)
        } catch {
            noteBackgroundAutomaticSyncFailure(
                stage: failureStage,
                error: error,
                executionMode: executionMode
            )
            statusIsError = true
            statusMessage = "Step sync failed: \(describe(error))"
            return .failed
        }
        #else
        noteBackgroundAutomaticSyncFailure(
            AutomaticSyncDiagnosticFailure(
                stage: .read,
                category: .operationFailed
            ),
            executionMode: executionMode
        )
        statusIsError = true
        statusMessage = "HealthKit is not available on this platform."
        return .failed
        #endif
    }

    @discardableResult
    func syncDailyActivityAggregates(
        typeCodes: [String] = DailyActivityAggregateSyncPolicy.defaultTypeCodes,
        executionMode: HealthBridgeSyncExecutionMode = .foreground,
        pendingGenerationRetirements: [String: Int] = [:]
    ) async -> Bool {
        let outcome = await performDailyActivityAggregates(
            typeCodes: typeCodes,
            executionMode: executionMode,
            pendingGenerationRetirements: pendingGenerationRetirements
        )
        return outcome.hasRecords
    }

    #if canImport(HealthKit)
    private func readDailyStatistics(
        typeCodes: [String], start: Date, end: Date, calendar: Calendar
    ) async throws -> [HealthKitDailyActivityAggregate] {
        if let readDailyActivityAggregates, manualDirectForeground == nil {
            return try await readDailyActivityAggregates(typeCodes, start, end, calendar)
        }
        let reader = HealthKitGenericQuantityReader()
        return try await HealthKitGenericQuantityReader.collectDailyActivityAggregates(
            typeCodes: typeCodes, start: start, end: end
        ) { entry in
            guard self.canContinueManualDirect else { throw CancellationError() }
            if let read = self.readDailyActivityAggregates {
                return try await read([entry.typeCode], start, end, calendar)
            }
            return try await reader.readDailyActivityAggregates(entry: entry, start: start, end: end, calendar: calendar)
        }
    }
    #endif

    private func performDailyActivityAggregates(
        typeCodes: [String],
        executionMode: HealthBridgeSyncExecutionMode,
        pendingGenerationRetirements: [String: Int],
        stepsRawAndDailyCoverage: Bool? = nil,
        earnedQuantityTurn: Int? = nil,
        projectionTurn: MailboxDailyProjectionTurn? = nil,
        validateDurableEnqueue: () throws -> Void = {}
    ) async -> QuantitySyncOutcome {
        guard let target = try? capturePayloadDeliveryTarget() else {
            noteBackgroundAutomaticSyncFailure(.unknown, executionMode: executionMode)
            statusIsError = true
            statusMessage = "Bridge URL is invalid."
            return .failed
        }

        #if canImport(HealthKit)
        var failureStage = AutomaticSyncDiagnosticFailureStage.read
        do {
            statusIsError = false
            statusMessage = "Reading HealthKit daily activity totals..."
            if executionMode.shouldRequestReadAuthorization {
                guard canContinueManualDirect else { throw CancellationError() }
                if let requestProjectionReadAuthorization {
                    try await requestProjectionReadAuthorization(typeCodes)
                } else {
                    try await HealthStoreAuthorizer().requestReadAuthorization(typeCodes: typeCodes)
                }
            }
            let now = Date()
            let calendar = Calendar.current
            let observedHistory = healthHistoryDepthStore.historyDepth
            let end = now
            let startOfToday = calendar.startOfDay(for: now)
            let fallbackDays = executionMode.cursorlessFallbackDays ?? 14
            let fallbackStart = calendar.date(byAdding: .day, value: -fallbackDays, to: startOfToday)
                ?? now.addingTimeInterval(TimeInterval(-fallbackDays * 24 * 60 * 60))
            let sourceKey = HealthBridgeAppleHealthSource.phone.sourceKey
            failureStage = .store
            try requireCurrentPayloadDeliveryTarget(target)
            let (cursorStore, progressScope) = try captureReceiverSyncProgressScope()
            let receiverBindingID = progressScope.receiverBindingID
            try validateDurableEnqueue()
            let cursorValue = try cursorStore.cursorValue(
                receiverBindingID: receiverBindingID,
                sourceKey: sourceKey,
                cursorKind: DailyActivityAggregateSyncPolicy.cursorKind
            )
            let shouldPersistSharedProgress = executionMode.shouldPersistSharedProgress(
                hadUsableCursor: ForegroundSyncWindowPolicy.hasUsableCursorValue(
                    cursorValue,
                    before: end
                )
            )
            let replayStart = ForegroundSyncWindowPolicy.windowStart(
                fallbackStart: fallbackStart,
                end: end,
                cursorValue: cursorValue,
                replayOverlapDays: 3,
                alignToStartOfDay: true,
                calendar: calendar
            )
            guard let outbox else { throw CompanionPrivateStorageError.outboxUnavailable }
            let repairStart = try outbox.projectionRepairStart(
                receiverBindingID: receiverBindingID, sourceKey: sourceKey, typeCodes: typeCodes
            )
            let start = min(replayStart, repairStart ?? replayStart)
            if executionMode == .automatic, requiresHandoff {
                guard canStartDirectRead else { return .heldForProgress }
                if automaticDirectPendingTypes != nil {
                    guard limitedDailyLane == nil, let lane = typeCodes.first else { return .heldForProgress }
                    limitedDailyLane = lane
                }
            }
            let observationOrder = try outbox.reserveDailyProjectionObservation(
                for: observationOwner(receiverBindingID), directTypes: target.route == .mailbox ? [] : typeCodes
            )
            failureStage = .read
            func chargeStatisticsTurn() throws {
                // A lock is not a statistics attempt. Charge every other outcome,
                // but only under the same binding and execution owner.
                try requireCurrentReceiverSyncProgressScope(progressScope)
                try requireCurrentPayloadDeliveryTarget(target)
                if executionMode == .automatic, automaticDirectPendingTypes != nil, let lane = typeCodes.first {
                    if requiresHandoff {
                        let daily = Set(collectingGenerations.keys.filter { usesDailyActivityProjection($0) })
                        backgroundSyncStore.noteDailyTurn(lane, pending: daily)
                    }
                    if let earnedQuantityTurn {
                        guard try outbox.takeDailyQuantityTurn(type: lane, binding: receiverBindingID,
                            connection: target.generation, pending: earnedQuantityTurn) == earnedQuantityTurn else {
                            throw CancellationError()
                        }
                    } else if stepsRawAndDailyCoverage == true, let generation = pendingGenerationRetirements[lane] {
                        try outbox.offerDailyStepsTurn(binding: receiverBindingID, connection: target.generation, generation: generation)
                    }
                }
            }
            try noteAutomaticSyncQueryStarted(executionMode: executionMode)
            let aggregates: [HealthKitDailyActivityAggregate]
            do {
                aggregates = try await readDailyStatistics(
                    typeCodes: typeCodes, start: start, end: end, calendar: calendar
                )
            } catch {
                if (error as? HKError)?.code != .errorDatabaseInaccessible { try chargeStatisticsTurn() }
                throw error
            }
            try chargeStatisticsTurn()
            guard canContinueManualDirect else { throw CancellationError() }
            noteAutomaticSyncQueryResult(
                checkedTypes: typeCodes,
                hasRecords: !aggregates.isEmpty,
                newestSampleEnd: nil, // Aggregate day boundaries are not newest-sample timestamps.
                executionMode: executionMode
            )
            try requireCurrentReceiverSyncProgressScope(progressScope)
            try requireCurrentPayloadDeliveryTarget(target)
            if target.route == .mailbox, stepsRawAndDailyCoverage != nil {
                failureStage = .store
                guard try outbox.pendingItems().isEmpty else { return .failed }
            }
            guard let aggregateBatch = DailyActivityAggregateSyncBatchFactory.makeDailyActivityAggregateBatch(
                aggregates: aggregates,
                typeCodes: typeCodes,
                windowStart: start,
                windowEnd: end,
                generatedAt: now
            ) else {
                statusIsError = false
                statusMessage = "No readable daily activity aggregate types are available. Nothing sent."
                return .failed
            }
            let hasValues = !aggregateBatch.samples.isEmpty
            try validateDurableEnqueue()
            if !hasValues, executionMode == .automatic { backgroundAutomaticSyncUnknownStatistics = true }
            try outbox.noteProjectionStatisticsWindow(
                batch: aggregateBatch, order: observationOrder, receiverBindingID: receiverBindingID,
                typeCodes: typeCodes, start: start, end: end, calendar: calendar,
                directGenerations: target.route == .mailbox ? [:] : pendingGenerationRetirements,
                history: observedHistory
            )
            var batch = aggregateBatch
            for typeCode in typeCodes {
                batch = try DailyProjectionObservation(
                    order: observationOrder, typeCode: typeCode,
                    statisticsWindow: HealthBridgeTimeWindow(
                        startTime: HealthBridgeUTCFormatter.string(from: start),
                        endTime: HealthBridgeUTCFormatter.string(from: end)
                    )
                ).appending(to: batch)
            }
            let coveredRetirements = try outbox.projectionRetirementsCovered(
                pendingGenerationRetirements, batch: batch, order: observationOrder,
                receiverBindingID: receiverBindingID
            )
            if executionMode == .automatic, coveredRetirements.count < pendingGenerationRetirements.count {
                backgroundAutomaticSyncUnknownStatistics = true
            }

            statusMessage = target.uploadStatus("\(batch.samples.count) daily activity total(s)")
            failureStage = .encoding
            let data = try encoder.encode(batch)
            let cursor = shouldPersistSharedProgress && hasValues
                ? batch.sync.cursors.first(where: {
                    $0.sourceKey == sourceKey
                        && $0.cursorKind == DailyActivityAggregateSyncPolicy.cursorKind
                })
                : nil
            let cursorCheckpoint = cursor.map {
                FileOutboxCursorCheckpoint(
                    receiverIdentity: receiverBindingID,
                    sourceKey: $0.sourceKey,
                    cursorKind: $0.cursorKind,
                    cursorValue: $0.cursorValue
                )
            }
            failureStage = .transport
            try requireCurrentReceiverSyncProgressScope(progressScope)
            try requireCurrentPayloadDeliveryTarget(target)
            let deliveryResult = try await uploadPayloadsWithOutbox(
                [data],
                to: target,
                cursorCheckpoint: cursorCheckpoint,
                executionMode: executionMode,
                packQuantity: true,
                validateDurableEnqueue: validateDurableEnqueue,
                pendingGenerationRetirements: coveredRetirements,
                stepsRawAndDailyCoverage: stepsRawAndDailyCoverage,
                mailboxDailyProjectionWork: projectionTurn.map(MailboxDailyProjectionWork.projection)
            )
            try requireCurrentReceiverSyncProgressScope(
                progressScope,
                deliveryGeneration: deliveryResult.connectionGeneration
            )
            try requireCurrentPayloadDeliveryTarget(target)
            let outboxNotice = lastOutboxNotice
            statusIsError = false
            statusMessage = deliveryStatusMessage(
                deliveryResult,
                uploadedDescription: "Synced \(batch.samples.count) daily activity total(s)",
                queuedDescription: "Queued \(batch.samples.count) daily activity total(s) behind earlier pending upload(s)",
                outboxNotice: outboxNotice
            )
            if executionMode == .automatic, target.route != .mailbox {
                let covered = hasValues && coveredRetirements.count == pendingGenerationRetirements.count
                return .directObservation(
                    .sealedObservation(pendingGenerationRetirements, hasRecords: hasValues, eligible: covered), hasRecords: hasValues
                )
            }
            if !hasValues { return .noPayload }
            return deliveryResult.directUpload == nil
                ? .queued(hasRecords: true)
                : .accepted(hasRecords: true)
        } catch is AutomaticSyncProgressHold {
            return .heldForProgress
        } catch let failure as DurablePayloadEnqueueFailure where failure.underlyingError is AutomaticSyncProgressHold {
            return .heldForProgress
        } catch {
            noteBackgroundAutomaticSyncFailure(
                stage: failureStage,
                error: error,
                executionMode: executionMode
            )
            statusIsError = true
            statusMessage = "Daily activity total sync failed: \(describe(error))"
            return .failed
        }
        #else
        noteBackgroundAutomaticSyncFailure(
            AutomaticSyncDiagnosticFailure(
                stage: .read,
                category: .operationFailed
            ),
            executionMode: executionMode
        )
        statusIsError = true
        statusMessage = "HealthKit is not available on this platform."
        return .failed
        #endif
    }

    func syncRecentWorkouts() async {
        guard let target = try? capturePayloadDeliveryTarget() else {
            statusIsError = true
            statusMessage = "Bridge URL is invalid."
            return
        }

        #if canImport(HealthKit)
        do {
            statusIsError = false
            statusMessage = "Reading workouts from HealthKit..."
            try await HealthStoreAuthorizer().requestReadAuthorization(healthTypes: [.workouts])
            let now = Date()
            let calendar = utcCalendar()
            let end = now
            let startOfToday = calendar.startOfDay(for: now)
            let fallbackStart = calendar.date(byAdding: .day, value: -14, to: startOfToday)
                ?? now.addingTimeInterval(-14 * 24 * 60 * 60)
            try requireCurrentPayloadDeliveryTarget(target)
            let (cursorStore, progressScope) = try captureReceiverSyncProgressScope()
            let receiverBindingID = progressScope.receiverBindingID
            let cursorValue = try cursorStore.cursorValue(
                receiverBindingID: receiverBindingID,
                sourceKey: "apple_health.phone",
                cursorKind: "foreground_workout_sync"
            )
            let start = ForegroundSyncWindowPolicy.windowStart(
                fallbackStart: fallbackStart,
                end: end,
                cursorValue: cursorValue,
                replayOverlapDays: 3,
                alignToStartOfDay: false,
                calendar: calendar
            )
            let workouts = try await HealthKitWorkoutReader().readWorkouts(start: start, end: end)
            try requireCurrentPayloadDeliveryTarget(target)
            let batch = WorkoutSyncBatchFactory.makeWorkoutBatch(
                workouts: workouts,
                windowStart: start,
                windowEnd: end,
                generatedAt: now
            )

            guard ForegroundSyncUploadPolicy.shouldUpload(batch) else {
                statusIsError = false
                statusMessage = "HealthKit returned no workout sync payload for the selected sync window. Nothing sent."
                return
            }

            let uploadDescription = batch.workouts.isEmpty
                ? "workout cursor-only sync"
                : "\(batch.workouts.count) workouts"
            statusMessage = target.uploadStatus(uploadDescription)
            let data = try encoder.encode(batch)
            let cursor = batch.sync.cursors.first(where: {
                $0.sourceKey == "apple_health.phone"
                    && $0.cursorKind == "foreground_workout_sync"
            })
            let cursorCheckpoint = cursor.map {
                FileOutboxCursorCheckpoint(
                    receiverIdentity: receiverBindingID,
                    sourceKey: $0.sourceKey,
                    cursorKind: $0.cursorKind,
                    cursorValue: $0.cursorValue
                )
            }
            try requireCurrentReceiverSyncProgressScope(progressScope)
            try requireCurrentPayloadDeliveryTarget(target)
            let deliveryResult = try await uploadPayloadsWithOutbox(
                [data],
                to: target,
                cursorCheckpoint: cursorCheckpoint
            )
            try requireCurrentReceiverSyncProgressScope(
                progressScope,
                deliveryGeneration: deliveryResult.connectionGeneration
            )
            try requireCurrentPayloadDeliveryTarget(target)
            let outboxNotice = lastOutboxNotice
            let totalMinutes = batch.workouts.reduce(0) { $0 + $1.durationSeconds } / 60
            statusIsError = false
            let resultDescription = batch.workouts.isEmpty
                ? "Recorded workout sync cursor"
                : "Synced \(batch.workouts.count) workouts (\(totalMinutes) min)"
            statusMessage = deliveryStatusMessage(
                deliveryResult,
                uploadedDescription: resultDescription,
                queuedDescription: "Queued \(uploadDescription) behind earlier pending upload(s)",
                outboxNotice: outboxNotice
            )
        } catch {
            statusIsError = true
            statusMessage = "Workout sync failed: \(describe(error))"
        }
        #else
        statusIsError = true
        statusMessage = "HealthKit is not available on this platform."
        #endif
    }

    @discardableResult
    func syncAnchoredWorkoutChanges(
        executionMode: HealthBridgeSyncExecutionMode = .foreground,
        pendingGenerationRetirements: [String: Int] = [:]
    ) async -> Bool {
        guard let target = try? capturePayloadDeliveryTarget() else {
            noteBackgroundAutomaticSyncFailure(.unknown, executionMode: executionMode)
            statusIsError = true
            statusMessage = "Bridge URL is invalid."
            return false
        }

        #if canImport(HealthKit)
        var failureStage = AutomaticSyncDiagnosticFailureStage.read
        do {
            statusIsError = false
            statusMessage = "Reading anchored workout changes from HealthKit..."
            if executionMode.shouldRequestReadAuthorization {
                guard canContinueManualDirect else { throw CancellationError() }
                if let requestProjectionReadAuthorization {
                    try await requestProjectionReadAuthorization([HealthBridgeHealthType.workouts.typeCode])
                } else {
                    try await HealthStoreAuthorizer().requestReadAuthorization(healthTypes: [.workouts])
                }
            }
            let now = Date()
            let calendar = utcCalendar()
            let sourceKey = HealthBridgeAppleHealthSource.phone.sourceKey
            failureStage = .store
            try requireCurrentPayloadDeliveryTarget(target)
            let (cursorStore, progressScope) = try captureReceiverSyncProgressScope()
            let receiverBindingID = progressScope.receiverBindingID
            let hasUploadedWorkoutRecords = coreLaneUploadProofStore.hasUploadedRecords(
                lane: .workouts,
                receiverBindingID: receiverBindingID
            )
            let storedAnchorCursorValue = try cursorStore.cursorValue(
                receiverBindingID: receiverBindingID,
                sourceKey: sourceKey,
                cursorKind: WorkoutSyncBatchFactory.anchoredCursorKind
            )
            let anchorCursorValue = CoreLaneSyncCursorPolicy.effectiveCursorValue(
                storedCursorValue: storedAnchorCursorValue,
                hasUploadedRecords: hasUploadedWorkoutRecords
            )
            let shouldPersistSharedProgress = executionMode.shouldPersistSharedProgress(
                hadUsableCursor: HealthKitAnchoredCursorPolicy.hasUsableCursorValue(
                    anchorCursorValue
                )
            )
            let storedBootstrapStartValue = try cursorStore.cursorValue(
                receiverBindingID: receiverBindingID,
                sourceKey: sourceKey,
                cursorKind: AnchoredWorkoutSyncPolicy.bootstrapStartCursorKind
            )
            let requestedHistoryStart: Date?
            if executionMode == .foreground {
                let depth = healthHistoryDepth.sanitized
                requestedHistoryStart = depth == .allAvailable
                    ? Date(timeIntervalSince1970: 0)
                    : depth.lowerBoundDate(now: now, calendar: calendar)
            } else {
                requestedHistoryStart = nil
            }
            let storedHistoryBackfillStartValue = try cursorStore.cursorValue(
                receiverBindingID: receiverBindingID,
                sourceKey: sourceKey,
                cursorKind: AnchoredWorkoutSyncPolicy.historicalBackfillCursorKind
            )
            let queryPlan = AnchoredWorkoutSyncPolicy.queryPlan(
                anchorCursorValue: anchorCursorValue,
                storedBootstrapStartValue: storedBootstrapStartValue,
                bootstrapLookbackDays: executionMode.cursorlessFallbackDays ?? AnchoredWorkoutSyncPolicy.bootstrapLookbackDays,
                clampStoredBootstrapToLookback: executionMode == .automatic,
                requestedHistoryStart: requestedHistoryStart,
                storedHistoryBackfillStartValue: storedHistoryBackfillStartValue,
                now: now,
                calendar: calendar
            )
            if shouldPersistSharedProgress, let bootstrapStart = queryPlan.bootstrapStartToPersist {
                try cursorStore.saveCursorValue(
                    HealthBridgeUTCFormatter.string(from: bootstrapStart),
                    receiverBindingID: receiverBindingID,
                    sourceKey: sourceKey,
                    cursorKind: AnchoredWorkoutSyncPolicy.bootstrapStartCursorKind
                )
            }
            failureStage = .read
            try noteAutomaticSyncQueryStarted(executionMode: executionMode)
            let workoutReader = HealthKitWorkoutReader()
            let changes: HealthKitAnchoredWorkoutChanges
            if let readAnchoredWorkoutChanges {
                changes = try await readAnchoredWorkoutChanges(anchorCursorValue, queryPlan.queryStart, now)
            } else {
                changes = try await workoutReader.readAnchoredWorkoutChanges(
                    anchorCursorValue: anchorCursorValue,
                    predicateStart: queryPlan.queryStart,
                    receivedAt: now
                )
            }
            noteAutomaticSyncQueryResult(
                checkedTypes: [HealthBridgeHealthType.workouts.typeCode],
                hasRecords: !changes.workouts.isEmpty || !changes.deletedWorkouts.isEmpty,
                newestSampleEnd: changes.workouts.map(\.end).max(),
                executionMode: executionMode
            )
            try requireCurrentPayloadDeliveryTarget(target)
            var payloads: [Data] = []
            var historicalWorkoutCount = 0
            var acknowledgedCoverageCandidate: Date?
            if let backfillStart = queryPlan.historicalBackfillStart,
               HealthKitAnchoredCursorPolicy.hasUsableCursorValue(anchorCursorValue) {
                failureStage = .read
                guard canContinueManualDirect else { throw CancellationError() }
                let historicalWorkouts: [HealthKitWorkoutSummary]
                if let readWorkoutHistory {
                    historicalWorkouts = try await readWorkoutHistory(backfillStart, now)
                } else {
                    historicalWorkouts = try await workoutReader.readWorkouts(start: backfillStart, end: now)
                }
                let backfillBatch = WorkoutSyncBatchFactory.makeWorkoutBatch(
                    workouts: historicalWorkouts,
                    windowStart: backfillStart,
                    windowEnd: now,
                    generatedAt: now,
                    cursorKind: AnchoredWorkoutSyncPolicy.historicalBackfillCursorKind
                )
                if !backfillBatch.workouts.isEmpty {
                    failureStage = .encoding
                    payloads += try WorkoutSyncBatchFactory.encodePayloads(backfillBatch, using: encoder)
                    historicalWorkoutCount = backfillBatch.workouts.count
                    acknowledgedCoverageCandidate = backfillStart
                }
            }
            let uploadedHistoricalWorkouts = historicalWorkoutCount > 0
            guard !changes.workouts.isEmpty
                || !changes.deletedWorkouts.isEmpty
                || uploadedHistoricalWorkouts
                || HealthKitAnchoredCursorPolicy.hasAdvanced(
                    from: anchorCursorValue,
                    to: changes.anchorCursorValue
                ) else {
                statusIsError = false
                statusMessage = "HealthKit workout anchor is unchanged. Nothing sent."
                return false
            }
            let batch = WorkoutSyncBatchFactory.makeAnchoredWorkoutBatch(
                changes: changes,
                generatedAt: now
            )
            let uploadedRecords = !batch.workouts.isEmpty
            if uploadedRecords, executionMode == .foreground, let bootstrapStart = queryPlan.queryStart {
                acknowledgedCoverageCandidate = bootstrapStart
            }

            if uploadedRecords || !batch.deletedRecords.isEmpty {
                failureStage = .encoding
                payloads += try WorkoutSyncBatchFactory.encodePayloads(batch, using: encoder)
            } else if !uploadedHistoricalWorkouts {
                guard ForegroundSyncUploadPolicy.shouldUpload(batch) else {
                    statusIsError = false
                    statusMessage = "HealthKit returned no anchored workout payload. Nothing sent."
                    return false
                }
                guard hasUploadedWorkoutRecords else {
                    statusIsError = false
                    statusMessage = "HealthKit returned no readable Workout records. Workout cursor was not advanced so future Health permission changes can backfill history."
                    return false
                }
                failureStage = .encoding
                payloads += try WorkoutSyncBatchFactory.encodePayloads(batch, using: encoder)
            }

            let uploadDescription = uploadedHistoricalWorkouts
                ? "workout history backfill and anchor sync"
                : batch.workouts.isEmpty && batch.deletedRecords.isEmpty
                    ? "workout anchor cursor-only sync"
                    : "\(batch.workouts.count) workout add/update(s), \(batch.deletedRecords.count) workout deletion(s)"
            statusMessage = target.uploadStatus(uploadDescription)
            let anchorCountsAsUploaded = uploadedRecords || uploadedHistoricalWorkouts
            let shouldPersistAnchorCursor = shouldPersistSharedProgress
                && CoreLaneSyncCursorPolicy.shouldPersistCursor(
                    uploadedRecords: anchorCountsAsUploaded,
                    hasUploadedRecords: hasUploadedWorkoutRecords
                )
            let cursorCheckpoint = shouldPersistAnchorCursor
                ? FileOutboxCursorCheckpoint(
                    receiverIdentity: receiverBindingID,
                    sourceKey: sourceKey,
                    cursorKind: WorkoutSyncBatchFactory.anchoredCursorKind,
                    cursorValue: changes.anchorCursorValue,
                    coreLaneUploadProof: anchorCountsAsUploaded ? .workouts : nil,
                    workoutHistoryStart: acknowledgedCoverageCandidate
                )
                : nil
            failureStage = .transport
            try requireCurrentReceiverSyncProgressScope(progressScope)
            try requireCurrentPayloadDeliveryTarget(target)
            let deliveryResult = try await uploadPayloadsWithOutbox(
                payloads,
                to: target,
                cursorCheckpoint: cursorCheckpoint,
                executionMode: executionMode,
                pendingGenerationRetirements: pendingGenerationRetirements
            )
            try requireCurrentReceiverSyncProgressScope(
                progressScope,
                deliveryGeneration: deliveryResult.connectionGeneration
            )
            try requireCurrentPayloadDeliveryTarget(target)
            let outboxNotice = lastOutboxNotice
            statusIsError = false
            let resultDescription = uploadedHistoricalWorkouts
                ? "Synced workout history backfill (\(historicalWorkoutCount) record(s)) and anchor changes"
                : batch.workouts.isEmpty && batch.deletedRecords.isEmpty
                    ? "Recorded workout anchor cursor"
                    : "Synced workout changes: added/updated \(batch.workouts.count), deleted \(batch.deletedRecords.count)"
            statusMessage = deliveryStatusMessage(
                deliveryResult,
                uploadedDescription: resultDescription,
                queuedDescription: "Queued \(uploadDescription) behind earlier pending upload(s)",
                outboxNotice: outboxNotice
            )
            return uploadedRecords || uploadedHistoricalWorkouts
        } catch {
            noteBackgroundAutomaticSyncFailure(
                stage: failureStage,
                error: error,
                executionMode: executionMode
            )
            statusIsError = true
            statusMessage = "Anchored workout sync failed: \(describe(error))"
            return false
        }
        #else
        noteBackgroundAutomaticSyncFailure(
            AutomaticSyncDiagnosticFailure(
                stage: .read,
                category: .operationFailed
            ),
            executionMode: executionMode
        )
        statusIsError = true
        statusMessage = "HealthKit is not available on this platform."
        return false
        #endif
    }

    private enum SleepPageProgress { case last, awaitingACK, committed }

    @discardableResult
    func syncRecentSleepSessions(
        executionMode: HealthBridgeSyncExecutionMode = .foreground,
        pendingGenerationRetirements: [String: Int] = [:],
        deferMissingProof: Bool = false,
        onPagePending: () -> Void = {}
    ) async -> Bool {
        var uploaded = false
        while true {
            var page = SleepPageProgress.last
            let result = await syncSleepPage(
                executionMode: executionMode, pendingGenerationRetirements: pendingGenerationRetirements,
                deferMissingProof: deferMissingProof, page: &page
            )
            uploaded = uploaded || result
            guard !Task.isCancelled, !statusIsError else { return result }
            if executionMode == .automatic {
                if page != .last { onPagePending() }
                return result
            }
            switch page {
            case .last:
                return uploaded
            case .committed:
                // Reopen the committed manifest. A deletion-only ACK also
                // advances its anchor, even though it reports no additions.
                continue
            case .awaitingACK:
                if settingsStore.activeTransport == .mailbox {
                    onPagePending()
                } else {
                    statusIsError = true
                    statusMessage = "Sleep sync paused. Retry the queued page before reading more changes."
                }
                return false
            }
        }
    }

    private func syncSleepPage(
        executionMode: HealthBridgeSyncExecutionMode,
        pendingGenerationRetirements: [String: Int],
        deferMissingProof: Bool,
        page: inout SleepPageProgress
    ) async -> Bool {
        guard let target = try? capturePayloadDeliveryTarget() else {
            noteBackgroundAutomaticSyncFailure(.unknown, executionMode: executionMode)
            statusIsError = true
            statusMessage = "Bridge URL is invalid."
            return false
        }

        #if canImport(HealthKit)
        let callIdentity = (
            settingsStore.receiverSettingsGenerationToken, settingsStore.receiverBindingID,
            settingsStore.receiverURLString, bootstrapRetryGeneration, backgroundSyncPreferenceGeneration
        )
        var failureStage = AutomaticSyncDiagnosticFailureStage.store
        do {
            if !privateStorageAdmissionReady {
                try await preparePrivateStorageForUploadAdmission()
            }
            guard let sleepManifestStore else {
                statusIsError = true
                statusMessage = "Sleep sync is unavailable because its private manifest store could not be opened."
                return false
            }
            guard let outbox else {
                throw CompanionPrivateStorageError.outboxUnavailable
            }
            guard let sleepSourceKey else {
                throw KeychainReceiverTokenStoreError.unavailable
            }
            try outbox.requireUploadAdmission()
            var snapshot = try sleepOperationSnapshot(
                store: sleepManifestStore, outbox: outbox, automatic: executionMode == .automatic
            )
            let validateSnapshot = { @MainActor in
                try self.validateSleepOperation(snapshot, store: sleepManifestStore, outbox: outbox)
            }
            let pending: SleepSyncPendingTransition?
            do {
                pending = try await sleepManifestStore.loadPendingForSync(validate: validateSnapshot)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try validateSnapshot()
                if let hold = try sleepFinalizationHold(in: outbox), hold.reason == .proofMissing { throw hold }
                throw error
            }
            if let pendingTransition = pending {
                try validateSnapshot()
                let needsMigration: Bool
                do {
                    needsMigration = try await SleepSyncValueWork.run {
                        let batch = try JSONDecoder().decode(HealthBridgeBatchV1.self, from: pendingTransition.payload)
                        return SleepSyncBatchFactory.requiresInstallationSourceMigration(
                            manifest: pendingTransition.manifest, pendingBatch: batch, expectedSourceKey: sleepSourceKey
                        )
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    try validateSnapshot()
                    if let hold = try sleepFinalizationHold(in: outbox), hold.reason == .proofMissing { throw hold }
                    throw error
                }
                let retainedDuringMigration = needsMigration
                    ? await backgroundOwnsSleepUpload(pendingTransition) : false
                try validateSnapshot()
                let matchesCurrentConnection =
                    settingsStore.receiverSettingsGenerationToken == pendingTransition.connectionGeneration
                    && settingsStore.receiverBindingID == pendingTransition.receiverBindingID
                    && target.generation == pendingTransition.connectionGeneration
                    && target.bindingID == pendingTransition.receiverBindingID
                if (needsMigration || !matchesCurrentConnection),
                   let hold = try sleepFinalizationHold(in: outbox) { throw hold }
                if (needsMigration || !matchesCurrentConnection),
                   try outbox.hasUncheckedDirectSleepAcknowledgment(for: pendingTransition) {
                    // The absent payload does not make an accepted journal obsolete.
                    // Only its original live scope can authorize cleanup.
                    refreshPendingOutboxCount()
                    statusIsError = true
                    statusMessage = "An accepted Sleep upload could not be finalized for this connection. Its recovery state was retained."
                    return false
                }
                if needsMigration {
                    if retainedDuringMigration {
                        statusIsError = true
                        statusMessage = "Waiting for background delivery to finish before migrating Sleep."
                        return false
                    }
                    if let itemID = pendingTransition.outboxItemID,
                       let obsoleteItem = try outbox.pendingItem(id: itemID) {
                        try outbox.invalidateSleep(obsoleteItem, matching: pendingTransition)
                        outbox.noteDiagnosticDelivery(itemID: obsoleteItem.id, outcome: .retired)
                    }
                    try sleepManifestStore.resetSynchronizationState()
                    _ = try sleepResetEpochStore.reserveEpoch(
                        after: pendingTransition.manifest.baselineResetEpoch ?? 0
                    )
                    snapshot.storage = try sleepManifestStore.revisionForSync()
                    snapshot.fifo = try outbox.pendingItems()
                    refreshPendingOutboxCount()
                } else {
                    if matchesCurrentConnection {
                        failureStage = .transport
                        let delivered = try await deliverPendingSleepTransition(
                            pendingTransition,
                            store: sleepManifestStore,
                            to: target,
                            executionMode: executionMode,
                            // This journal predates the current opportunity's read.
                            // Existing FIFO tokens remain valid; a recreated item
                            // cannot retire a newer generation it has not queried.
                            pendingGenerationRetirements: [:], page: &page
                        )
                        try requireCurrentPayloadDeliveryTarget(target)
                        if executionMode != .automatic {
                            return delivered
                        }
                        failureStage = .store
                        snapshot.storage = try sleepManifestStore.revisionForSync()
                        snapshot.fifo = try outbox.pendingItems()
                        let remaining = try await sleepManifestStore.loadPendingForSync(validate: validateSnapshot)
                        try validateSnapshot()
                        if remaining != nil {
                            return delivered
                        }
                    } else {
                        let trackedItemStillExists = try pendingTransition.outboxItemID.map { itemID in
                            try outbox.pendingItem(id: itemID) != nil
                        } ?? false
                        if trackedItemStillExists {
                            refreshPendingOutboxCount()
                            statusIsError = true
                            statusMessage = "A pending Sleep upload belongs to an earlier connection. It is quarantined and must be deleted before Sleep sync can continue."
                            return false
                        }
                        try validateSnapshot()
                        try sleepManifestStore.resetSynchronizationState()
                        snapshot.storage = try sleepManifestStore.revisionForSync()
                        refreshPendingOutboxCount()
                    }
                }
            }
            let validate = { @MainActor in
                try validateSnapshot()
                if let hold = try self.sleepFinalizationHold(in: outbox) { throw hold }
            }
            try validate()
            statusIsError = false
            statusMessage = "Reading anchored Sleep Analysis changes from HealthKit..."
            if executionMode.shouldRequestReadAuthorization {
                guard canContinueManualDirect else { throw CancellationError() }
                if let requestProjectionReadAuthorization {
                    try await requestProjectionReadAuthorization([HealthBridgeHealthType.sleepAnalysis.typeCode])
                } else {
                    try await HealthStoreAuthorizer().requestReadAuthorization(healthTypes: [.sleepAnalysis])
                }
            }
            try requireCurrentPayloadDeliveryTarget(target)
            let now = Date()
            let currentReceiverGeneration = settingsStore.receiverSettingsGenerationToken
            guard let currentReceiverBindingID = settingsStore.receiverBindingID else {
                throw CancellationError()
            }
            let currentHistoryDepth = healthHistoryDepth.sanitized
            let requestedHistoryStartDate = currentHistoryDepth.lowerBoundDate(
                now: now,
                calendar: utcCalendar()
            )
            var storedManifest = try await sleepManifestStore.loadManifestForSync(validate: validate)
            let manifestSnapshot = storedManifest
            let sourceMigrationRequired = try await SleepSyncValueWork.run {
                manifestSnapshot.map {
                    SleepSyncBatchFactory.requiresInstallationSourceMigration(
                        manifest: $0, pendingBatch: nil, expectedSourceKey: sleepSourceKey
                    )
                } ?? false
            }
            try validate()
            let baselineReservationRequired = storedManifest == nil
                || storedManifest?.receiverSettingsGeneration != currentReceiverGeneration
                || storedManifest?.historyDepth != currentHistoryDepth
                || storedManifest?.sourceKey != sleepSourceKey
                || storedManifest?.baselineResetEpoch == nil
                || sourceMigrationRequired
            if baselineReservationRequired {
                let resetEpoch = try sleepResetEpochStore.plannedEpoch(
                    after: storedManifest?.baselineResetEpoch ?? 0
                )
                let canRetainIdentity = !sourceMigrationRequired
                    && storedManifest?.sourceKey == sleepSourceKey
                let reservation = SleepSyncBatchFactory.makeManifestReservation(
                    receiverSettingsGeneration: currentReceiverGeneration,
                    historyDepth: currentHistoryDepth,
                    historyStartDate: requestedHistoryStartDate,
                    sourceKey: sleepSourceKey,
                    baselineResetEpoch: resetEpoch,
                    identityNamespace: canRetainIdentity
                        ? (storedManifest?.identityNamespace ?? UUID())
                        : UUID(),
                    nextRevisionSequence: canRetainIdentity
                        ? (storedManifest?.nextRevisionSequence ?? 1)
                        : 1
                )
                guard terminalPayloadActionAdmissionIsOpen, !Task.isCancelled else {
                    throw CancellationError()
                }
                storedManifest = reservation
            }
            let plannedManifest = storedManifest
            let manifestPlan = try await SleepSyncValueWork.run {
                SleepSyncBatchFactory.manifestPlan(
                    plannedManifest,
                    receiverSettingsGeneration: currentReceiverGeneration,
                    historyDepth: currentHistoryDepth,
                    requestedHistoryStartDate: requestedHistoryStartDate
                )
            }
            try validate()
            failureStage = .read
            try noteAutomaticSyncQueryStarted(executionMode: executionMode)
            let changes: HealthKitAnchoredSleepChanges
            if let readAnchoredSleepChanges {
                changes = try await readAnchoredSleepChanges(manifestPlan.anchorCursorValue, manifestPlan.historyStartDate, now)
            } else {
                changes = try await HealthKitSleepReader().readAnchoredSleepChanges(
                    anchorCursorValue: manifestPlan.anchorCursorValue,
                    historyStartDate: manifestPlan.historyStartDate,
                    receivedAt: now
                )
            }
            try validate()
            try HealthKitSleepReader.validatePage(changes, after: manifestPlan.anchorCursorValue)
            let newestSampleEnd = try await SleepSyncValueWork.run { changes.addedSamples.map(\.end).max() }
            try validate()
            noteAutomaticSyncQueryResult(
                checkedTypes: [HealthBridgeHealthType.sleepAnalysis.typeCode],
                hasRecords: !changes.addedSamples.isEmpty || !changes.deletedSamples.isEmpty,
                newestSampleEnd: newestSampleEnd,
                executionMode: executionMode
            )
            try Task.checkCancellation()
            try requireCurrentConnectionGeneration(currentReceiverGeneration)
            try requireCurrentPayloadDeliveryTarget(target)
            guard settingsStore.receiverBindingID == currentReceiverBindingID else {
                throw CancellationError()
            }
            failureStage = .encoding
            let preparation = try await sleepSyncPreparer.prepare(
                plan: manifestPlan,
                changes: changes,
                receiverSettingsGeneration: currentReceiverGeneration,
                historyDepth: currentHistoryDepth,
                generatedAt: now,
                mailbox: target.route == .mailbox
            )
            try Task.checkCancellation()
            try requireCurrentConnectionGeneration(currentReceiverGeneration)
            try requireCurrentPayloadDeliveryTarget(target)
            guard settingsStore.receiverBindingID == currentReceiverBindingID else {
                throw CancellationError()
            }

            try validate()
            guard let preparation else {
                statusIsError = false
                statusMessage = "HealthKit returned no readable Sleep records. No deletion was inferred and no sleep anchor was advanced."
                return false
            }
            let transition = preparation.transition
            let batch = transition.batch
            let uploadedRecords = !batch.sleepSessions.isEmpty
            let hasRecordChanges = uploadedRecords || !batch.deletedRecords.isEmpty
            let uploadDescription = hasRecordChanges
                ? "\(batch.sleepSessions.count) sleep revision(s), \(batch.deletedRecords.count) sleep deletion(s)"
                : "sleep anchor cursor-only sync"
            statusMessage = target.uploadStatus(uploadDescription)
            let pendingTransition = SleepSyncPendingTransition(
                payload: preparation.payload,
                manifest: transition.manifest,
                receiverBindingID: currentReceiverBindingID,
                connectionGeneration: currentReceiverGeneration,
                mayHaveMoreChanges: changes.mayHaveMoreChanges ? true : nil
            )
            guard terminalPayloadActionAdmissionIsOpen, !Task.isCancelled else {
                throw CancellationError()
            }
            failureStage = .store
            if baselineReservationRequired {
                guard let reservation = plannedManifest, let epoch = reservation.baselineResetEpoch else {
                    throw SleepResetEpochStoreError.invalidStoredEpoch
                }
                try sleepResetEpochStore.reservePlannedEpoch(epoch)
                snapshot.storage = try await sleepManifestStore.saveManifestForSync(reservation, validate: validate)
                try validate()
            }
            snapshot.storage = try await sleepManifestStore.savePendingForSync(pendingTransition, validate: validate)
            try validate()
            refreshPendingOutboxCount()
            failureStage = .transport
            return try await deliverPendingSleepTransition(
                pendingTransition,
                store: sleepManifestStore,
                to: target,
                executionMode: executionMode,
                // A full HealthKit page may have a successor. Its ACK can
                // checkpoint this page but cannot retire the observer yet.
                pendingGenerationRetirements: changes.mayHaveMoreChanges ? [:] : pendingGenerationRetirements,
                page: &page
            )
        } catch {
            guard !Task.isCancelled, terminalPayloadActionAdmissionIsOpen,
                  callIdentity == (
                    settingsStore.receiverSettingsGenerationToken, settingsStore.receiverBindingID,
                    settingsStore.receiverURLString, bootstrapRetryGeneration, backgroundSyncPreferenceGeneration
                  ) else { return false }
            if let hold = error as? AcceptedFinalizationHold, let message = acceptedFinalizationRecoveryMessage {
                statusIsError = !(deferMissingProof && hold.reason == .proofMissing)
                statusMessage = message
                return false
            }
            noteBackgroundAutomaticSyncFailure(
                stage: failureStage,
                error: error,
                executionMode: executionMode
            )
            statusIsError = true
            statusMessage = "Anchored sleep sync failed: \(describe(error))"
            return false
        }
        #else
        noteBackgroundAutomaticSyncFailure(
            AutomaticSyncDiagnosticFailure(
                stage: .read,
                category: .operationFailed
            ),
            executionMode: executionMode
        )
        statusIsError = true
        statusMessage = "HealthKit is not available on this platform."
        return false
        #endif
    }

    private func deliverPendingSleepTransition(
        _ pendingTransition: SleepSyncPendingTransition,
        store: SleepSyncManifestStoring,
        to target: PayloadDeliveryTarget,
        executionMode: HealthBridgeSyncExecutionMode,
        pendingGenerationRetirements: [String: Int],
        page: inout SleepPageProgress
    ) async throws -> Bool {
        guard terminalPayloadActionAdmissionIsOpen, !Task.isCancelled else {
            throw CancellationError()
        }
        try requireCurrentPayloadDeliveryTarget(target)
        guard target.generation == pendingTransition.connectionGeneration,
              target.bindingID == pendingTransition.receiverBindingID else {
            throw CancellationError()
        }
        try requireCurrentConnectionGeneration(pendingTransition.connectionGeneration)
        let fullPage = pendingTransition.mayHaveMoreChanges == true
        page = fullPage ? .awaitingACK : .last

        guard let outbox else { throw CompanionPrivateStorageError.outboxUnavailable }
        var snapshot = try sleepOperationSnapshot(
            store: store, outbox: outbox, automatic: executionMode == .automatic
        )
        let validate = { @MainActor in
            try self.requireCurrentPayloadDeliveryTarget(target)
            try self.validateSleepOperation(snapshot, store: store, outbox: outbox)
        }
        @MainActor func finishAcceptedSleep(itemID: String) async throws {
            guard let cursorStore else { throw CompanionPrivateStorageError.cursorStoreUnavailable }
            let finalizer = OutboxDeliveryCursorFinalizer(
                outbox: outbox, cursorStore: cursorStore, proofStore: coreLaneUploadProofStore,
                pendingGenerationStore: backgroundSyncStore
            )
            let finalized = try await withSleepStorageOrigin {
                try await finalizer.recoverDirectSleepAcknowledgment(
                    itemID: itemID, receiverBindingID: target.bindingID,
                    receiverGeneration: target.generation, sleepStore: store,
                    validate: {
                        try self.requireCurrentPayloadDeliveryTarget(target)
                        try self.validateSleepOperationContext(snapshot, store: store, outbox: outbox)
                    }
                )
            }
            guard finalized else {
                try validate()
                if try outbox.acceptedFinalizationHold(matching: (itemID, target.bindingID))?.reason == .proofMissing,
                   let hold = try sleepFinalizationHold(in: outbox), hold.reason == .proofMissing { throw hold }
                throw FileOutboxCursorCheckpointError.pendingCommit
            }
            snapshot.storage = try store.revisionForSync()
            snapshot.fifo = try outbox.pendingItems()
            try validate()
        }
        let (uploadedRecords, hasRecordChanges) = try await SleepSyncValueWork.run {
            let batch = try? JSONDecoder().decode(HealthBridgeBatchV1.self, from: pendingTransition.payload)
            let uploaded = !(batch?.sleepSessions.isEmpty ?? true)
            return (uploaded, uploaded || !(batch?.deletedRecords.isEmpty ?? true))
        }
        try validate()
        var trackedTransition = pendingTransition
        let trackedItemExists = snapshot.fifo.contains { $0.id == pendingTransition.outboxItemID }
        // A scoped cleanup intent still owns its place in the FIFO. An older,
        // unchecked ACK can also need recovery after its payload was removed.
        if case .directHTTP = target.route,
           let itemID = pendingTransition.outboxItemID,
           try (outbox.hasDirectSleepCleanupIntent(
               itemID: itemID, receiverBindingID: target.bindingID, receiverGeneration: target.generation
           ) || (!trackedItemExists && outbox.hasUncheckedDirectAcknowledgment(
               itemID: itemID, receiverBindingID: target.bindingID
           ))) {
            try await finishAcceptedSleep(itemID: itemID)
            refreshPendingOutboxCount()
            if let hold = acceptedFinalizationHold, hold.reason == .proofMissing,
               hold.affectedTypeCodes.contains(HealthBridgeHealthType.sleepAnalysis.typeCode) { throw hold }
            statusIsError = false
            if fullPage { page = .committed }
            statusMessage = "Recovered the accepted Sleep transition. Pending outbox: \(pendingOutboxCount)."
            return uploadedRecords
        }
        if let hold = try sleepFinalizationHold(in: outbox) { throw hold }
        if !trackedItemExists {
            let owned = await backgroundOwnsSleepUpload(trackedTransition)
            try validate()
            if let hold = try sleepFinalizationHold(in: outbox) { throw hold }
            if owned {
                statusMessage = "The Sleep upload is still owned by background delivery. Waiting for durable finalization before retrying."
                statusIsError = true
                return false
            }
            guard trackedTransition.payload.count <= target.byteLimit else { throw BatchSizeError.savedSleepTransitionTooLarge }
            #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
            observeSleepEnqueueAttemptForTesting()
            #endif
            let enqueueResult = try outbox.enqueueIfAbsent(
                trackedTransition.payload,
                receiverIdentity: trackedTransition.receiverBindingID,
                pendingGenerationRetirements: pendingGenerationRetirements,
                direct: directPacker == nil && (target.route == .mailbox || !outbox.hasStagedSizeHold) ? nil : try DirectUploadLedger(
                    batches: [JSONDecoder().decode(HealthBridgeBatchV1.self, from: trackedTransition.payload)],
                    generation: target.generation, generations: pendingGenerationRetirements, checkpoints: []
                )
            )
            if enqueueResult.wasInserted, directPacker != nil {
                stage(.seal, HealthBridgeHealthType.sleepAnalysis.typeCode, at: Date())
            }
            snapshot.fifo = try outbox.pendingItems()
            trackedTransition = trackedTransition.assigningOutboxItemID(enqueueResult.item.id)
            snapshot.storage = try await withSleepStorageOrigin {
                try await store.savePendingForSync(trackedTransition, validate: validate)
            }
            try validate()
            refreshPendingOutboxCount()
            if enqueueResult.wasInserted {
                if directPacker != nil {
                    sealedSequences += 1
                    sealedFiles += 1
                }
                schedulePendingBackgroundOutboxUploadsIfAllowed()
            }
        }
        try validate()
        guard let outboxItemID = trackedTransition.outboxItemID else { throw CocoaError(.fileWriteUnknown) }
        if executionMode == .automatic, case .directHTTP = target.route {
            schedulePendingBackgroundOutboxUploadsIfAllowed()
            statusIsError = false
            statusMessage = "Sleep transition is durably journaled and queued for background delivery. Pending outbox: \(pendingOutboxCount)."
            return false
        }
        if snapshot.fifo.first?.id != outboxItemID {
            schedulePendingBackgroundOutboxUploadsIfAllowed()
            statusIsError = false
            statusMessage = "Sleep transition is durably journaled behind an earlier queued upload. Pending outbox: \(pendingOutboxCount)."
            return false
        }
        let upload: (
            summary: FileOutboxFlushSummary,
            lastDirectUploadResult: ReceiverUploadResult?,
            acceptedDirectItemIDs: Set<String>
        )
        do {
            upload = try await uploadPendingOutbox(outbox, to: target, executionMode: executionMode)
        } catch let conflict as RejectedSleepBaselineOutboxItem {
            try await recoverRejectedSleepBaseline(conflict)
            statusIsError = true
            statusMessage = "Receiver required a newer Sleep reset epoch. The rejected transition was retired crash-safely and a receiver-safe epoch was reserved."
            return false
        }
        try requireCurrentPayloadDeliveryTarget(target)
        try validateSleepOperationContext(snapshot, store: store, outbox: outbox)
        snapshot.fifo = try outbox.pendingItems()
        refreshPendingOutboxCount()
        if snapshot.fifo.contains(where: { $0.id == outboxItemID }) {
            guard try store.revisionForSync() == snapshot.storage else { throw CancellationError() }
            statusIsError = false
            statusMessage = "Sleep transition is durably journaled and queued for FIFO retry. Pending outbox: \(pendingOutboxCount). \(Self.firstFailureSentence(upload.summary))"
            return false
        }
        if target.route == .mailbox {
            guard pendingTransition.hasFinalizedMailboxProof(
                try outbox.deliveryState(for: outboxItemID)
            ) else {
                throw CancellationError()
            }
        } else {
            guard upload.acceptedDirectItemIDs.contains(outboxItemID) else { throw CancellationError() }
        }
        snapshot.storage = try store.revisionForSync()
        let manifest = try await store.loadManifestForSync(validate: validate)
        let pending = try await store.loadPendingForSync(validate: validate)
        let complete = try await SleepSyncValueWork.run {
            pending == nil && manifest == pendingTransition.manifest
        }
        try validate()
        guard complete else { throw CancellationError() }
        if fullPage { page = .committed }
        statusIsError = false
        statusMessage = target.route == .mailbox || hasRecordChanges
            ? "Synced the durable authoritative sleep transition. Pending outbox: \(pendingOutboxCount)."
            : "Recorded the durable sleep anchor transition. Pending outbox: \(pendingOutboxCount)."
        return uploadedRecords
    }

    func syncSupportedQuantityMetrics() async {
        await syncQuantityMetrics(
            typeCodes: supportedForegroundQuantityTypeCodes,
            mode: .foreground
        )
    }

    private func usesDailyActivityProjection(_ typeCode: String) -> Bool {
        FileOutbox.projectsDailyActivity(typeCode)
    }

    @discardableResult
    private func reaggregateActivityIfNeeded(
        typeCode: String, executionMode: HealthBridgeSyncExecutionMode,
        retirements: [String: Int], validateDurableEnqueue: () throws -> Void = {}
    ) async -> QuantitySyncOutcome {
        guard usesDailyActivityProjection(typeCode) else { return .noPayload }
        return await performDailyActivityAggregates(
            typeCodes: [typeCode], executionMode: executionMode,
            pendingGenerationRetirements: retirements.filter { $0.key == typeCode },
            validateDurableEnqueue: validateDurableEnqueue
        )
    }

    private var supportedForegroundQuantityTypeCodes: [String] {
        enabledBroadQuantityTypeCodes
    }

    private var enabledBroadQuantityTypeCodes: [String] {
        HealthBridgeBackgroundSync.supportedAutomaticQuantityTypeCodes
    }

    private var enabledHealthPermissionTypeCodes: [String] {
        HealthBridgeBackgroundSync.supportedUnifiedReadTypeCodes
    }

    private func syncBackgroundAutomaticQuantityMetrics(
        typeCodes: [String],
        historyDepth: HealthHistoryDepth,
        pendingGenerationRetirements: [String: Int]
    ) async -> QuantityCollectionAdmission {
        return await syncQuantityMetrics(
            typeCodes: typeCodes,
            mode: .background,
            historyDepth: historyDepth,
            pendingGenerationRetirements: pendingGenerationRetirements
        )
    }

    private enum QuantitySyncMode: Equatable {
        case foreground
        case background

        var executionMode: HealthBridgeSyncExecutionMode {
            switch self {
            case .foreground:
                return .foreground
            case .background:
                return .automatic
            }
        }

        var emptySelectionMessage: String {
            switch self {
            case .foreground:
                return "No supported quantity types are available on this device. Nothing sent."
            case .background:
                return "No supported quantity work was planned for this background run. Nothing sent."
            }
        }

        var noSamplesMessage: String {
            switch self {
            case .foreground:
                return "HealthKit returned no supported quantity samples. Cursors were not advanced so future permission changes can still backfill history."
            case .background:
                return "HealthKit returned no supported quantity samples during bounded background catch-up. Cursors were not advanced."
            }
        }

        var failurePrefix: String {
            switch self {
            case .foreground:
                return "Supported quantity sync failed"
            case .background:
                return "Background quantity sync failed"
            }
        }

        func readingStatus(metricCount: Int) -> String {
            switch self {
            case .foreground:
                return "Requesting read access and reading \(metricCount) supported quantity type(s) from HealthKit..."
            case .background:
                return "Reading new data and bounded catch-up for \(metricCount) supported quantity type(s) from HealthKit..."
            }
        }
    }

    private enum QuantityCollectionAdmission {
        case directObservation(AutomaticSyncTypeResult)
        case attempted
        case enqueuedMailboxWork
        case heldForReceiverSupport
        case heldForProgress(typeCodes: Set<String>)
    }

    @discardableResult
    private func syncQuantityMetrics(
        typeCodes rawTypeCodes: [String],
        mode: QuantitySyncMode,
        historyDepth: HealthHistoryDepth? = nil,
        pendingGenerationRetirements: [String: Int] = [:]
    ) async -> QuantityCollectionAdmission {
        guard let target = try? capturePayloadDeliveryTarget() else {
            guard !Task.isCancelled else { return .attempted }
            noteBackgroundAutomaticSyncFailure(.unknown, executionMode: mode.executionMode)
            statusIsError = true
            statusMessage = "Bridge URL is invalid."
            return .attempted
        }

        var admission = QuantityCollectionAdmission.attempted
        #if canImport(HealthKit)
            var failureStage = AutomaticSyncDiagnosticFailureStage.store
            var progressHeldTypeCodes: Set<String> = []
            let availableRawTypeCodes = HealthKitReadTypeCatalog.availableTypeCodes(
                forTypeCodes: rawTypeCodes
            )
            let nutritionSupport: NutritionSupport
            do {
                nutritionSupport = availableRawTypeCodes.contains(where: NutritionCompatibility.isNutrition)
                    ? try await refreshNutritionSupport() : .unknown
                if mode == .background, requiresHandoff, !canStartDirectRead { return .heldForProgress(typeCodes: Set(availableRawTypeCodes)) }
            } catch is CancellationError {
                return .attempted
            } catch {
                guard !Task.isCancelled else { return .attempted }
                noteBackgroundAutomaticSyncFailure(
                    stage: .store, error: error, executionMode: mode.executionMode
                )
                statusIsError = true
                statusMessage = "\(mode.failurePrefix): \(describe(error))"
                return .attempted
            }
            let selectedTypeCodes = GenericQuantityCoveragePolicy
                .coveragePlan(availableTypeCodes: availableRawTypeCodes)
                .availableEntries
                .map(\.typeCode)
                .filter {
                    !NutritionCompatibility.isNutrition($0)
                        || (nutritionSupport == .supported && NutritionCompatibility.typeCodes.contains($0))
                }
            guard !selectedTypeCodes.isEmpty else {
                statusIsError = false
                statusMessage = mode.emptySelectionMessage
                return availableRawTypeCodes.contains(where: NutritionCompatibility.isNutrition)
                    && nutritionSupport != .supported ? .heldForReceiverSupport : .attempted
            }

            let sourceKey = HealthBridgeAppleHealthSource.phone.sourceKey
            let progressStorage: (FileSyncCursorStore, ReceiverSyncProgressScope)
            do {
                try requireCurrentPayloadDeliveryTarget(target)
                progressStorage = try captureReceiverSyncProgressScope()
            } catch {
                noteBackgroundAutomaticSyncFailure(
                    stage: .store,
                    error: error,
                    executionMode: mode.executionMode
                )
                statusIsError = true
                statusMessage = describe(error)
                return .attempted
            }
            let (cursorStore, progressScope) = progressStorage
            let receiverBindingID = progressScope.receiverBindingID
            let now = Date()
            let calendar = utcCalendar()
            let selectedHistoryDepth = historyDepth ?? healthHistoryDepthStore.historyDepth
            let selectedEntries = GenericQuantityCoveragePolicy
                .coveragePlan(availableTypeCodes: selectedTypeCodes)
                .availableEntries
            let displayNamesByTypeCode = Dictionary(
                uniqueKeysWithValues: selectedEntries.map { ($0.typeCode, $0.displayName) }
            )
            let historicalBackfillTypeCodes: [String]
            switch mode {
            case .foreground:
                historicalBackfillTypeCodes = HealthHistoricalBackfillPolicy.sparseAllAvailableTypeCodes(
                    selectedTypeCodes: selectedTypeCodes,
                    historyDepth: selectedHistoryDepth
                )
            case .background:
                historicalBackfillTypeCodes = []
            }
            if !historicalBackfillTypeCodes.isEmpty {
                historicalBackfillStateStore.start(
                    typeCodes: historicalBackfillTypeCodes,
                    historyDepth: selectedHistoryDepth
                )
                refreshHistoricalBackfillPublishedStateIfAllowed()
            }

            statusIsError = false
            statusMessage = mode.readingStatus(metricCount: selectedTypeCodes.count)
            let reader = HealthKitGenericQuantityReader()
            var completedTypeCodes: [String] = []
            var skippedMetricDescriptions: [String] = []
            var totalSampleCount = 0
            var totalDeletedCount = 0
            var totalBatchCount = 0
            var queuedAnyPayload = false
            var stagedAnyPayload = false

            for typeCode in selectedTypeCodes {
                if automaticDirectPendingTypes?.contains(typeCode) == true { continue }
                do {
                    failureStage = .store
                    try requireCurrentReceiverSyncProgressScope(progressScope)
                    try requireCurrentPayloadDeliveryTarget(target)
                    guard let outbox else { throw CompanionPrivateStorageError.outboxUnavailable }
                    if mode == .background, automaticDirectPendingTypes != nil, usesDailyActivityProjection(typeCode),
                       limitedDailyLane == nil, let pending = pendingGenerationRetirements[typeCode],
                       let earned = try outbox.takeDailyQuantityTurn(
                           type: typeCode, binding: receiverBindingID, connection: target.generation, pending: pending, consume: false
                       ) {
                        collectingGenerations[typeCode] = earned
                        let daily = await performDailyActivityAggregates(
                            typeCodes: [typeCode], executionMode: .automatic,
                            pendingGenerationRetirements: [typeCode: earned], earnedQuantityTurn: earned
                        )
                        try requireCurrentReceiverSyncProgressScope(progressScope)
                        try requireCurrentPayloadDeliveryTarget(target)
                        if case .directObservation(let result, _) = daily { return .directObservation(result) }
                        return .heldForProgress(typeCodes: [typeCode])
                    }
                    let projectsMailboxRaw = mode == .background && target.route == .mailbox && usesDailyActivityProjection(typeCode)
                    let currentTurn = {
                        try outbox.mailboxDailyProjectionTurn(
                            typeCode: typeCode, receiverIdentity: receiverBindingID, connectionGeneration: target.generation
                        )
                    }
                    let turn = projectsMailboxRaw ? try currentTurn() : nil
                    let validateMailboxProgress = {
                        guard mode == .background, case .mailbox = target.route else { return }
                        try self.requireCurrentPayloadDeliveryTarget(target)
                        try self.requireNoPendingAutomaticMailboxProgressHold(typeCode: typeCode, outbox: outbox)
                        if projectsMailboxRaw, try currentTurn() != turn { throw AutomaticSyncProgressHold() }
                    }
                    if let turn {
                        let projection = await performDailyActivityAggregates(
                            typeCodes: [typeCode], executionMode: mode.executionMode,
                            pendingGenerationRetirements: pendingGenerationRetirements.filter {
                                $0.key == typeCode && $0.value == turn.observerGeneration
                            },
                            projectionTurn: turn, validateDurableEnqueue: validateMailboxProgress
                        )
                        try requireCurrentReceiverSyncProgressScope(progressScope)
                        try requireCurrentPayloadDeliveryTarget(target)
                        switch projection {
                        case .failed:
                            progressHeldTypeCodes.insert(typeCode)
                            try validateMailboxProgress()
                        case .heldForProgress:
                            progressHeldTypeCodes.insert(typeCode)
                            continue
                        case .noPayload, .accepted, .queued, .directObservation:
                            admission = .enqueuedMailboxWork
                            continue
                        }
                    }
                    let sharedCursorValue = try cursorStore.cursorValue(
                        receiverBindingID: receiverBindingID,
                        sourceKey: sourceKey,
                        cursorKind: GenericQuantitySyncBatchFactory.anchoredCursorKind(
                            for: typeCode
                        )
                    )
                    let automaticCursorValue = mode == .background
                        ? try cursorStore.cursorValue(
                            receiverBindingID: receiverBindingID,
                            sourceKey: sourceKey,
                            cursorKind: GenericQuantitySyncBatchFactory
                                .automaticAnchoredCursorKind(for: typeCode)
                        )
                        : nil
                    let cursorOwnership = GenericQuantityAnchoredCursorOwnershipPolicy.resolve(
                        typeCode: typeCode,
                        executionMode: mode.executionMode,
                        sharedCursorValue: sharedCursorValue,
                        automaticCursorValue: automaticCursorValue
                    )
                    let legacyTimestampCursorValues = try GenericQuantityAnchoredSyncPolicy
                        .legacyTimestampCursorKinds(for: typeCode)
                        .compactMap { cursorKind in
                            try cursorStore.cursorValue(
                                receiverBindingID: receiverBindingID,
                                sourceKey: sourceKey,
                                cursorKind: cursorKind
                            )
                        }
                    let legacyTimestampCursorValue = GenericQuantityAnchoredSyncPolicy
                        .earliestUsableTimestampCursorValue(legacyTimestampCursorValues)
                    guard let queryPlan = GenericQuantityAnchoredSyncPolicy.queryPlan(
                        typeCode: typeCode,
                        anchorCursorValue: cursorOwnership.cursorValue,
                        legacyTimestampCursorValue: legacyTimestampCursorValue,
                        historyDepth: selectedHistoryDepth,
                        now: now,
                        calendar: calendar
                    ) else {
                        continue
                    }
                    let shouldPersistSharedProgress = mode.executionMode.shouldPersistSharedProgress(
                        hadUsableCursor: HealthKitAnchoredCursorPolicy.hasUsableCursorValue(
                            sharedCursorValue
                        )
                    )
                    let hadUsableSelectedCursor = HealthKitAnchoredCursorPolicy.hasUsableCursorValue(
                        cursorOwnership.cursorValue
                    )
                    let canPersistSelectedProgress = shouldPersistSharedProgress
                        || cursorOwnership.isIndependentAutomaticFallback

                    let observationOrder = try outbox.reserveDailyProjectionObservation(
                        for: observationOwner(receiverBindingID),
                        directTypes: target.route == .mailbox ? [] : [queryPlan.canonicalTypeCode]
                    )
                    failureStage = .read
                    try noteAutomaticSyncQueryStarted(executionMode: mode.executionMode)
                    let changes: HealthKitAnchoredQuantityChanges
                    if let readAnchoredQuantityChanges {
                        changes = try await readAnchoredQuantityChanges(
                            queryPlan.canonicalTypeCode, cursorOwnership.cursorValue,
                            queryPlan.predicateStart, now
                        )
                    } else {
                        changes = try await reader.readAnchoredQuantityChanges(
                            typeCode: queryPlan.canonicalTypeCode,
                            anchorCursorValue: cursorOwnership.cursorValue,
                            predicateStart: queryPlan.predicateStart,
                            receivedAt: now
                        )
                    }
                    noteAutomaticSyncQueryResult(
                        checkedTypes: [queryPlan.canonicalTypeCode],
                        hasRecords: !changes.samples.isEmpty || !changes.deletedSamples.isEmpty,
                        newestSampleEnd: changes.samples.map(\.end).max(),
                        executionMode: mode.executionMode
                    )
                    try requireCurrentReceiverSyncProgressScope(progressScope)
                    try requireCurrentPayloadDeliveryTarget(target)
                    if NutritionCompatibility.isNutrition(typeCode) {
                        nutritionNotice = changes.samples.isEmpty && changes.deletedSamples.isEmpty
                            ? "Nutrition has no observed data. Read access is unknown; this is not a numeric zero."
                            : ""
                    }
                    let anchorAdvanced = HealthKitAnchoredCursorPolicy.hasAdvanced(
                        from: cursorOwnership.cursorValue,
                        to: changes.anchorCursorValue
                    )
                    let shouldIncludeAnchor = GenericQuantityAnchoredProgressPolicy
                        .shouldIncludeAnchor(
                            canPersistSharedProgress: canPersistSelectedProgress,
                            hadUsableAnchor: hadUsableSelectedCursor,
                            anchorAdvanced: anchorAdvanced,
                            activeSampleCount: changes.samples.count,
                            deletedSampleCount: changes.deletedSamples.count
                        )
                    let rawBatches = GenericQuantitySyncBatchFactory.makeAnchoredQuantityBatches(
                        changes: changes,
                        generatedAt: now,
                        includeAnchorCursor: shouldIncludeAnchor,
                        cursorKind: cursorOwnership.cursorKind
                    ).filter(ForegroundSyncUploadPolicy.shouldUpload)
                    let batches = try outbox.prepareProjectionRawBatches(
                        rawBatches, order: observationOrder, receiverBindingID: receiverBindingID,
                        typeCode: typeCode,
                        fallbackStart: selectedHistoryDepth.lowerBoundDate(now: now)
                            ?? queryPlan.predicateStart ?? changes.windowStart,
                        end: now, calendar: .current
                    )
                    guard !batches.isEmpty else {
                        if turn != nil { continue }
                        let projection = await reaggregateActivityIfNeeded(
                            typeCode: typeCode, executionMode: mode.executionMode,
                            retirements: pendingGenerationRetirements, validateDurableEnqueue: validateMailboxProgress
                        )
                        if case .heldForProgress = projection { progressHeldTypeCodes.insert(typeCode) }
                        try requireCurrentReceiverSyncProgressScope(progressScope)
                        try requireCurrentPayloadDeliveryTarget(target)
                        if case .directObservation(let result, _) = projection {
                            return .directObservation(result)
                        }
                        continue
                    }

                    failureStage = .encoding
                    let payloads = try batches.flatMap { batch -> [Data] in
                        if !NutritionCompatibility.containsNutrition(batch) {
                            return try DirectBatchPacker.encodeRawQuantity(batch, byteLimit: target.byteLimit)
                        }
                        return [try encoder.encode(batch)]
                    }
                    let cursorCheckpoint = shouldIncludeAnchor
                        ? FileOutboxCursorCheckpoint(
                            receiverIdentity: receiverBindingID,
                            sourceKey: sourceKey,
                            cursorKind: cursorOwnership.cursorKind,
                            cursorValue: changes.anchorCursorValue
                        )
                        : nil
                    failureStage = .transport
                    try requireCurrentReceiverSyncProgressScope(progressScope)
                    try requireCurrentPayloadDeliveryTarget(target)
                    let deliveryResult = try await uploadPayloadsWithOutbox(
                        payloads,
                        to: target,
                        cursorCheckpoint: cursorCheckpoint,
                        executionMode: mode.executionMode,
                        // Independent quantities must not spend the collection owner's
                        // lifetime on HTTP before later selected lanes can journal.
                        // Daily activity retains its raw-before-projection acceptance.
                        deferDirectDelivery: mode == .background
                            && !HealthBridgeBackgroundSync.dailyActivityTypeCodes.contains(typeCode),
                        packQuantity: true,
                        validateDurableEnqueue: validateMailboxProgress,
                        // Nutrition has no separate daily-activity owner; its receipt retires this generation.
                        pendingGenerationRetirements: usesDailyActivityProjection(typeCode)
                            ? [:] : pendingGenerationRetirements,
                        mailboxDailyProjectionWork: projectsMailboxRaw ? pendingGenerationRetirements[typeCode].map {
                            .raw(typeCode: typeCode, observerGeneration: $0, connectionGeneration: target.generation)
                        } : nil
                    )
                    try requireCurrentReceiverSyncProgressScope(
                        progressScope,
                        deliveryGeneration: deliveryResult.connectionGeneration
                    )
                    try requireCurrentPayloadDeliveryTarget(target)
                    if projectsMailboxRaw {
                        admission = .enqueuedMailboxWork
                    } else if automaticDirectPendingTypes == nil || deliveryResult.directUpload != nil {
                        await reaggregateActivityIfNeeded(
                            typeCode: typeCode, executionMode: mode.executionMode,
                            retirements: pendingGenerationRetirements
                        )
                    }
                    try requireCurrentReceiverSyncProgressScope(progressScope)
                    try requireCurrentPayloadDeliveryTarget(target)
                    switch deliveryResult.state {
                    case .staged: stagedAnyPayload = true
                    case .queued: queuedAnyPayload = true
                    case .uploaded: break
                    }
                    quantityObservationStore.markObserved(typeCodes: [queryPlan.canonicalTypeCode])
                    if historicalBackfillTypeCodes.contains(queryPlan.canonicalTypeCode),
                       shouldIncludeAnchor {
                        historicalBackfillStateStore.markCompleted(queryPlan.canonicalTypeCode)
                        refreshHistoricalBackfillPublishedStateIfAllowed()
                    }
                    completedTypeCodes.append(queryPlan.canonicalTypeCode)
                    totalSampleCount += batches.reduce(0) { $0 + $1.samples.count }
                    totalDeletedCount += batches.reduce(0) { $0 + $1.deletedRecords.count }
                    totalBatchCount += batches.count
                } catch let enqueueFailure as DurablePayloadEnqueueFailure {
                    if enqueueFailure.underlyingError is AutomaticSyncProgressHold {
                        progressHeldTypeCodes.insert(typeCode)
                        continue
                    }
                    noteBackgroundAutomaticSyncFailure(
                        stage: .store,
                        error: enqueueFailure.underlyingError,
                        executionMode: mode.executionMode
                    )
                    if enqueueFailure.durableItemCount > 0 {
                        queuedAnyPayload = true
                    }
                    if enqueueFailure.underlyingError is CancellationError {
                        if mode == .background {
                            statusIsError = true
                        }
                        return .attempted
                    }
                    let name = displayNamesByTypeCode[typeCode] ?? typeCode
                    skippedMetricDescriptions.append(
                        "\(name) — \(supportedMetricSkipReason(enqueueFailure.underlyingError))"
                    )
                } catch is CancellationError {
                    noteBackgroundAutomaticSyncFailure(
                        AutomaticSyncDiagnosticFailure(
                            stage: failureStage,
                            category: .cancellation
                        ),
                        executionMode: mode.executionMode
                    )
                    if mode == .background {
                        statusIsError = true
                    }
                    return .attempted
                } catch {
                    noteBackgroundAutomaticSyncFailure(
                        stage: failureStage,
                        error: error,
                        executionMode: mode.executionMode
                    )
                    if readInterruptedByProtection { return .attempted }
                    let name = displayNamesByTypeCode[typeCode] ?? typeCode
                    skippedMetricDescriptions.append("\(name) — \(supportedMetricSkipReason(error))")
                }
            }

            if !progressHeldTypeCodes.isEmpty {
                return .heldForProgress(typeCodes: progressHeldTypeCodes)
            }
            guard !completedTypeCodes.isEmpty else {
                if case .enqueuedMailboxWork = admission { return admission }
                if skippedMetricDescriptions.count == selectedTypeCodes.count {
                    statusIsError = true
                    statusMessage = "\(mode.failurePrefix): \(skippedAdditionalMetricsMessage(skippedMetricDescriptions))"
                } else {
                    statusIsError = false
                    statusMessage = mode.noSamplesMessage
                }
                return .attempted
            }

            statusIsError = false
            if stagedAnyPayload {
                statusMessage = "Preparing quantity updates for Direct delivery."
                return admission
            }
            let metricList = Array(Set(completedTypeCodes)).sorted().joined(separator: ", ")
            let chunkDescription = totalBatchCount > completedTypeCodes.count
                ? " in \(totalBatchCount) ordered batches"
                : ""
            let resultDescription: String
            if totalSampleCount == 0 && totalDeletedCount == 0 {
                resultDescription = "Recorded anchored quantity cursor(s) for \(metricList)"
            } else {
                resultDescription = "Synced anchored quantity changes for \(metricList): added/updated \(totalSampleCount), deleted \(totalDeletedCount)\(chunkDescription)"
            }
            let skipNotice = skippedMetricDescriptions.isEmpty
                ? ""
                : " \(skippedAdditionalMetricsMessage(skippedMetricDescriptions))"
            let queueNotice = queuedAnyPayload
                ? " Exact ordered payload sequence(s) are durably queued for FIFO retry."
                : ""
            statusMessage = "\(resultDescription).\(queueNotice) Pending outbox: \(pendingOutboxCount).\(lastOutboxNotice)\(skipNotice)"
        #else
        noteBackgroundAutomaticSyncFailure(
            AutomaticSyncDiagnosticFailure(
                stage: .read,
                category: .operationFailed
            ),
            executionMode: mode.executionMode
        )
        statusIsError = true
        statusMessage = "HealthKit is not available on this platform."
        #endif
        return admission
    }

    // An immutable target for one collection/delivery operation, never a stored connection.
    private struct PayloadDeliveryTarget: Equatable {
        enum Route: Equatable {
            case directHTTP(URL)
            case mailbox
        }

        let route: Route
        let generation: String
        let bindingID: String

        var byteLimit: Int {
            BatchPayloadLimit.bytes(mailbox: route == .mailbox)
        }

        func uploadStatus(_ description: String) -> String {
            switch route {
            case .directHTTP(let url):
                return "Uploading \(description) to \(url.host() ?? url.absoluteString)..."
            case .mailbox:
                return "Queueing \(description) for encrypted iCloud mailbox publication..."
            }
        }
    }

    private func capturePayloadDeliveryTarget() throws -> PayloadDeliveryTarget {
        try Task.checkCancellation()
        return try currentPayloadDeliveryTarget()
    }

    // A durable Mailbox commit can predate task cancellation. Recheck its
    // authority independently of whether the task may start more work.
    private func currentPayloadDeliveryTarget() throws -> PayloadDeliveryTarget {
        let generation = settingsStore.receiverSettingsGenerationToken
        if let missingObservationOrder { throw missingObservationOrder }
        guard let bindingID = settingsStore.healthUploadBindingID else {
            throw CancellationError()
        }
        let route: PayloadDeliveryTarget.Route
        switch settingsStore.activeTransport {
        case .mailbox:
            // The canonical record also supports existing URL-bearing Mailbox connections;
            // committedMailboxBindingID intentionally only projects HTTP-free restoration.
            guard let record = try settingsStore.currentConnectionRecordV2(),
                  record.activation == .paired(activeTransport: .mailbox),
                  case .available(let identity) = record.mailboxIdentity,
                  record.localScope.generation == settingsStore.receiverSettingsGeneration,
                  record.localScope.bindingID == bindingID,
                  identity.opaqueBinding == bindingID else {
                throw ProductionMailboxDeliveryError.invalidIdentity
            }
            let keys = try mailboxKeyStore.publicSummary()
            guard keys.state == .active,
                  keys.signingKeyID == identity.deviceSigningKeyID,
                  keys.agreementKeyID == identity.deviceAgreementKeyID else {
                throw ProductionMailboxDeliveryError.invalidIdentity
            }
            route = .mailbox
        case .directHTTP:
            guard let scope = try settingsStore.directUploadSnapshot(),
                  scope.binding == bindingID, scope.generation == generation,
                  let url = URL(string: receiverURLString),
                  scope.direct.receiverURLString == url.absoluteString else {
                throw CancellationError()
            }
            route = .directHTTP(url)
        case nil:
            throw CancellationError()
        }
        guard connectionTerminalBarrier.allowsPostResponseMutation(
            capturedGeneration: generation, currentGeneration: settingsStore.receiverSettingsGenerationToken
        ), settingsStore.receiverBindingID == bindingID else { throw CancellationError() }
        return PayloadDeliveryTarget(route: route, generation: generation, bindingID: bindingID)
    }

    private func requireCurrentPayloadDeliveryTarget(_ target: PayloadDeliveryTarget) throws {
        try requireCurrentConnectionGeneration(target.generation)
        guard try capturePayloadDeliveryTarget() == target else { throw CancellationError() }
    }

    private func requireCurrentAcceptedDirectTarget(_ target: PayloadDeliveryTarget) throws {
        guard connectionTerminalBarrier.allowsPostResponseMutation(
            capturedGeneration: target.generation, currentGeneration: settingsStore.receiverSettingsGenerationToken
        ) else { throw CancellationError() }
        // A response already accepted by the receiver belongs to the committed
        // connection, not to the URL draft used to request a settings change.
        guard !terminalRecoveryRequestIsActive, !taskUIPublicationIsSuppressed,
              case .directHTTP(let url) = target.route,
              let scope = try settingsStore.directUploadSnapshot(),
              scope.generation == target.generation, scope.binding == target.bindingID,
              scope.direct.receiverURLString == url.absoluteString else {
            throw CancellationError()
        }
    }

    private struct PayloadDelivery {
        enum State {
            case staged, queued
            case uploaded(ReceiverUploadResult)
        }

        let state: State
        let connectionGeneration: String

        var directUpload: ReceiverUploadResult? {
            guard case .uploaded(let result) = state else { return nil }
            return result
        }
    }

    private struct AutomaticSyncProgressHold: Error {}

    private func automaticMailboxHeldTypeCodes(
        _ typeCodes: Set<String>, in outbox: FileOutbox
    ) throws -> Set<String> {
        let holds = try outbox.pendingProgressHolds(
            intersecting: typeCodes,
            receiverIdentity: settingsStore.receiverBindingID
        )
        let pendingCursorKinds = Set(holds.cursorCheckpoints
            .filter { $0.receiverIdentity == settingsStore.receiverBindingID }
            .map(\.cursorKind))
        return holds.generationRetirementTypeCodes.union(holds.pendingProjectionTypeCodes).union(typeCodes.filter { typeCode in
            if pendingCursorKinds.contains(DailyActivityAggregateSyncPolicy.cursorKind),
               usesDailyActivityProjection(typeCode) {
                return true
            }
            if typeCode == HealthBridgeHealthType.workouts.typeCode {
                return pendingCursorKinds.contains(WorkoutSyncBatchFactory.anchoredCursorKind)
            }
            return pendingCursorKinds.contains(GenericQuantityForegroundSyncPolicy.cursorKind(for: typeCode))
                || pendingCursorKinds.contains(GenericQuantitySyncBatchFactory.anchoredCursorKind(for: typeCode))
                || pendingCursorKinds.contains(GenericQuantitySyncBatchFactory.automaticAnchoredCursorKind(for: typeCode))
        })
    }

    private func requireNoPendingAutomaticMailboxProgressHold(
        typeCode: String, outbox: FileOutbox
    ) throws {
        if try automaticMailboxHeldTypeCodes([typeCode], in: outbox).contains(typeCode) {
            throw AutomaticSyncProgressHold()
        }
    }

    private func deliveryStatusMessage(
        _ delivery: PayloadDelivery,
        uploadedDescription: String,
        queuedDescription: String,
        outboxNotice: String
    ) -> String {
        if case .staged = delivery.state { return "Preparing quantity updates for Direct delivery." }
        if let uploadResult = delivery.directUpload {
            return "\(uploadedDescription) with HTTP \(uploadResult.statusCode). Pending outbox: \(pendingOutboxCount).\(outboxNotice)"
        }
        let cursorDetail = settingsStore.activeTransport == .mailbox
            ? "Local cursor remains held until authenticated receiver acknowledgment."
            : "Local cursor remains held until Direct receiver acceptance."
        return "\(queuedDescription) in local outbox for FIFO retry. \(cursorDetail) Pending outbox: \(pendingOutboxCount).\(outboxNotice)"
    }

    private func shouldStopManualSyncForPendingMailboxAcknowledgment() async -> Bool {
        guard pendingOutboxCount > 0, settingsStore.activeTransport == .mailbox,
              let outbox, let binding = settingsStore.receiverBindingID else { return false }
        do {
            try await preparePendingNutrition(outbox)
            return try !outbox.nutritionCompatibleItems(for: binding, support: .unknown).isEmpty
        } catch {
            return true
        }
    }

    private func uploadPayloadsWithOutbox(
        _ payloads: [Data],
        to target: PayloadDeliveryTarget,
        cursorCheckpoint: FileOutboxCursorCheckpoint? = nil,
        executionMode: HealthBridgeSyncExecutionMode = .foreground,
        deferDirectDelivery: Bool = false,
        packQuantity: Bool = false,
        validateDurableEnqueue: () throws -> Void = {},
        pendingGenerationRetirements: [String: Int] = [:],
        stepsRawAndDailyCoverage: Bool? = nil,
        mailboxDailyProjectionWork: MailboxDailyProjectionWork? = nil,
        onDurableEnqueue: () throws -> Void = {}
    ) async throws -> PayloadDelivery {
        guard !hasPendingPairing, !Task.isCancelled else {
            throw CancellationError()
        }
        let expectedGeneration = target.generation
        try requireCurrentPayloadDeliveryTarget(target)
        lastOutboxNotice = ""
        guard !payloads.isEmpty else {
            throw ReceiverClientError.nonHTTPResponse
        }
        guard privateStorageAdmissionReady else {
            throw CompanionPrivateStorageError.sleepManifestUnavailable
        }
        guard let outbox else {
            throw CompanionPrivateStorageError.outboxUnavailable
        }
        try BatchPayloadLimit.check(payloads, mailbox: target.route == .mailbox)
        var direct: DirectUploadLedger?
        let collectingDirect = executionMode == .automatic && directPacker != nil
        if case .directHTTP = target.route, collectingDirect || outbox.hasStagedSizeHold {
            try validateDurableEnqueue()
            if collectingDirect, !backgroundSyncEnabled { throw CancellationError() }
            if packQuantity, !requiresHandoff, payloads.count == 1,
               try directPacker?.append(payloads[0], checkpoint: cursorCheckpoint,
                                        generations: collectingGenerations,
                                        retirements: pendingGenerationRetirements) == true {
                outbox.automaticSyncDiagnosticDraft?.stageQuantity()
                return PayloadDelivery(state: .staged, connectionGeneration: expectedGeneration)
            }
            let batches = try payloads.map { try JSONDecoder().decode(HealthBridgeBatchV1.self, from: $0) }
            if !batches.contains(where: NutritionCompatibility.containsNutrition) {
                direct = try DirectUploadLedger(
                    batches: batches, generation: expectedGeneration, generations: collectingDirect ? collectingGenerations : [:],
                    checkpoints: [cursorCheckpoint].compactMap { $0 }
                )
            }
        }
        let initialItemIDs = Set(try outbox.pendingItems().map(\.id))
        try requireCurrentPayloadDeliveryTarget(target)
        try enqueuePayloads(
            payloads,
            into: outbox,
            expectedGeneration: expectedGeneration,
            cursorCheckpoint: cursorCheckpoint,
            validateDurableEnqueue: validateDurableEnqueue,
            pendingGenerationRetirements: pendingGenerationRetirements,
            stepsRawAndDailyCoverage: stepsRawAndDailyCoverage,
            mailboxDailyProjectionWork: mailboxDailyProjectionWork, direct: direct
        )
        try onDurableEnqueue()
        if collectingDirect {
            let lanes = (direct?.types ?? []).union(pendingGenerationRetirements.keys)
            automaticSyncRuntime?.resolveObservers(collectingGenerations.filter { lanes.contains($0.key) })
        }
        let enqueuedItemIDs = collectingDirect ? [] : Set(try outbox.pendingItems().map(\.id))
            .subtracting(initialItemIDs)

        if target.route == .mailbox {
            lastOutboxNotice = " Exact payload sequence is durably queued for encrypted iCloud mailbox publication."
            schedulePendingBackgroundOutboxUploadsIfAllowed()
            return PayloadDelivery(
                state: .queued,
                connectionGeneration: expectedGeneration
            )
        }

        if automaticDirectPendingTypes != nil || deferDirectDelivery || !executionMode.shouldAttemptInlineDirectDelivery {
            #if os(iOS)
            if collectingDirect {
                _ = await transitionHandoff?.value
                _ = await automaticDirectHandoff?()
            }
            #endif
            lastOutboxNotice = " Exact payload sequence is durably queued for background Direct delivery."
            schedulePendingBackgroundOutboxUploadsIfAllowed()
            return PayloadDelivery(
                state: .queued,
                connectionGeneration: expectedGeneration
            )
        }

        let upload = try await uploadPendingOutbox(
            outbox,
            to: target,
            executionMode: executionMode
        )
        try requireCurrentPayloadDeliveryTarget(target)
        let remainingItemIDs = Set(try outbox.pendingItems().map(\.id))
        refreshPendingOutboxCount()
        if upload.summary.failedCount > 0
            || !enqueuedItemIDs.isDisjoint(with: remainingItemIDs) {
            lastOutboxNotice = upload.summary.failedDescriptions.first.map {
                " Durable Direct retry remains queued: \($0)"
            } ?? " Durable Direct retry remains queued."
            schedulePendingBackgroundOutboxUploadsIfAllowed()
            return PayloadDelivery(
                state: .queued,
                connectionGeneration: expectedGeneration
            )
        }
        guard let lastResult = upload.lastDirectUploadResult else {
            throw ReceiverClientError.nonHTTPResponse
        }
        return PayloadDelivery(
            state: .uploaded(lastResult),
            connectionGeneration: expectedGeneration
        )
    }

    private func sealStagedQuantities(into outbox: FileOutbox, target: PayloadDeliveryTarget) throws {
        guard let files = directPacker?.files, !files.isEmpty else { return }
        directPacker = DirectBatchPacker(generation: target.generation)
        do {
            for file in files {
                try enqueuePayloads(
                    [file.payload], into: outbox, expectedGeneration: target.generation,
                    cursorCheckpoint: file.ledger.checkpoints.first,
                    pendingGenerationRetirements: file.retirements, direct: file.ledger
                )
            }
            if !statusIsError {
                statusMessage = "Quantity updates are durably queued for Direct delivery."
            }
        } catch {
            if !Task.isCancelled, (try? capturePayloadDeliveryTarget()) == target {
                statusIsError = true
                statusMessage = "Health Bridge could not finish saving quantity updates. Unsaved changes remain pending."
            }
            throw error
        }
    }

    private func enqueuePayloads(
        _ payloads: [Data],
        into outbox: FileOutbox,
        expectedGeneration: String,
        cursorCheckpoint: FileOutboxCursorCheckpoint?,
        validateDurableEnqueue: () throws -> Void = {},
        pendingGenerationRetirements: [String: Int],
        stepsRawAndDailyCoverage: Bool? = nil,
        mailboxDailyProjectionWork: MailboxDailyProjectionWork? = nil,
        direct: DirectUploadLedger? = nil
    ) throws {
        guard terminalPayloadActionAdmissionIsOpen, !Task.isCancelled else {
            throw CancellationError()
        }
        try requireCurrentConnectionGeneration(expectedGeneration)
        guard let receiverIdentity = settingsStore.receiverBindingID else {
            throw CancellationError()
        }
        let initialItemIDs = Set(try outbox.pendingItems().map(\.id))
        var successfulEnqueueCount = 0
        var enqueueWasAttempted = false
        do {
            guard terminalPayloadActionAdmissionIsOpen, !Task.isCancelled else {
                throw CancellationError()
            }
            try requireCurrentConnectionGeneration(expectedGeneration)
            try validateDurableEnqueue()
            enqueueWasAttempted = true
            successfulEnqueueCount = try outbox.enqueueSequence(
                payloads,
                receiverIdentity: receiverIdentity,
                cursorCheckpoint: cursorCheckpoint,
                pendingGenerationRetirements: pendingGenerationRetirements,
                stepsRawAndDailyCoverage: stepsRawAndDailyCoverage,
                mailboxDailyProjectionWork: mailboxDailyProjectionWork, direct: direct
            ).count
            if directPacker != nil {
                sealedSequences += 1
                sealedFiles += successfulEnqueueCount
                // Record the committed lanes before any publication can suspend
                // or resume a transfer. Nutrition uses retirements without a ledger.
                automaticSyncDiagnosticStore.measure(
                    .seal, types: direct?.types ?? Set(pendingGenerationRetirements.keys), now: Date()
                )
            }
        } catch {
            let finalItems = try? outbox.pendingItems()
            let finalItemIDs = finalItems.map { Set($0.map(\.id)) }
            if let finalItems {
                outbox.noteDiagnosticEnqueue(
                    finalItems.filter { !initialItemIDs.contains($0.id) }, complete: false,
                    types: direct?.types ?? []
                )
            }
            let durableItemCount = DurablePayloadEnqueueAccounting.durableItemCount(
                initialItemIDs: initialItemIDs,
                finalItemIDs: finalItemIDs,
                successfulEnqueueCount: successfulEnqueueCount,
                enqueueWasAttempted: enqueueWasAttempted
            )
            if cursorCheckpoint == nil,
               mailboxDailyProjectionWork == nil,
               pendingGenerationRetirements.isEmpty,
               durableItemCount == payloads.count {
                refreshPendingOutboxCount()
                return
            }
            if durableItemCount > 0 {
                refreshPendingOutboxCount()
                schedulePendingBackgroundOutboxUploadsIfAllowed()
            }
            throw DurablePayloadEnqueueFailure(
                durableItemCount: durableItemCount,
                underlyingError: error
            )
        }
        if directPacker == nil { refreshPendingOutboxCount() }
    }

    private func retryPrivateStoreInitialization() throws {
        do {
            try settingsStore.ensureAtomicConnectionRecord()
            connectionStateNeedsRecovery = false
        } catch {
            if ReceiverConnectionRecordRecoveryPolicy.requiresDestructiveRecovery(error) {
                connectionStateNeedsRecovery = true
                hasPendingPrivateStorageRecovery = true
                hasTransientPrivateStorageFailure = false
            } else {
                connectionStateNeedsRecovery = false
                hasTransientPrivateStorageFailure = true
            }
            throw error
        }
        if cursorStore == nil {
            guard let cursorStoreFileURL else {
                cursorStateNeedsRecovery = false
                hasTransientPrivateStorageFailure = true
                throw CompanionPrivateStorageError.cursorStoreUnavailable
            }
            do {
                cursorStore = try FileSyncCursorStore(fileURL: cursorStoreFileURL)
            } catch FileSyncCursorStoreError.invalidData {
                cursorStateNeedsRecovery = true
                hasPendingPrivateStorageRecovery = true
                hasTransientPrivateStorageFailure = false
                throw FileSyncCursorStoreError.invalidData
            } catch {
                cursorStateNeedsRecovery = false
                hasTransientPrivateStorageFailure = true
                throw error
            }
        }
        do {
            guard let cursorStore else {
                throw CompanionPrivateStorageError.cursorStoreUnavailable
            }
            try cursorStore.validateReadableAndWritable()
            cursorStateNeedsRecovery = false
        } catch FileSyncCursorStoreError.invalidData {
            cursorStore = nil
            cursorStateNeedsRecovery = true
            hasPendingPrivateStorageRecovery = true
            hasTransientPrivateStorageFailure = false
            throw FileSyncCursorStoreError.invalidData
        } catch {
            cursorStore = nil
            cursorStateNeedsRecovery = false
            hasTransientPrivateStorageFailure = true
            throw error
        }
        do {
            if sleepManifestStore == nil {
                guard let sleepManifestFileURL else {
                    throw CompanionPrivateStorageError.sleepManifestUnavailable
                }
                sleepManifestStore = try FileSleepSyncManifestStore(
                    fileURL: sleepManifestFileURL
                )
            }
            if outbox == nil {
                guard let outboxDirectoryURL else {
                    throw CompanionPrivateStorageError.outboxUnavailable
                }
                outbox = try FileOutbox(directory: outboxDirectoryURL)
                outbox?.recoverySettingsStore = settingsStore
                outbox?.automaticSyncDiagnosticStore = automaticSyncDiagnosticStore
            }
            guard let outbox else {
                throw CompanionPrivateStorageError.outboxUnavailable
            }
            guard !outbox.requiresLegacyDirectDrain else { throw FileOutboxCompatibilityError.unverifiedDirectLedger }
            let currentBearerToken = try settingsStore.loadBearerToken()
            let currentBindingID = settingsStore.receiverBindingID
            let mailboxBindingID = try Self.validatedMailboxBindingID(
                settingsStore: settingsStore,
                mailboxKeyStore: mailboxKeyStore,
                bearerToken: currentBearerToken
            )
            let hasHTTPSettings = Self.receiverSettingsAreComplete(
                urlString: settingsStore.receiverURLString,
                bearerToken: currentBearerToken
            )
            if let currentBindingID {
                guard hasHTTPSettings || mailboxBindingID == currentBindingID else {
                    throw KeychainReceiverTokenStoreError.invalidData
                }
                if hasHTTPSettings {
                    _ = try outbox.migrateLegacyHashedReceiverIdentities(
                        currentReceiverURLString: settingsStore.receiverURLString,
                        currentBearerToken: currentBearerToken,
                        currentBindingID: currentBindingID
                    )
                }
            }
            guard ReceiverOutboxAdmissionPolicy.isReady(
                pendingReceiverIdentities: try outbox.pendingItems().map(\.receiverIdentity),
                currentBindingID: currentBindingID,
                hasBearerToken: !currentBearerToken.isEmpty,
                committedMailboxBindingID: mailboxBindingID
            ) else {
                throw ReceiverOutboxIdentityError.unknownReceiverIdentity
            }
        } catch {
            outboxIdentityMigrationReady = false
            if error is FileOutboxCompatibilityError {
                hasTransientPrivateStorageFailure = false
                noteDirectHold(.legacyLedger)
            } else if ReceiverConnectionRecordRecoveryPolicy.requiresDestructiveRecovery(error) {
                connectionStateNeedsRecovery = true
                hasPendingPrivateStorageRecovery = true
                hasTransientPrivateStorageFailure = false
            } else if error is ReceiverOutboxIdentityError {
                hasPendingPrivateStorageRecovery = true
                hasTransientPrivateStorageFailure = false
            } else {
                hasTransientPrivateStorageFailure = true
            }
            throw error
        }
        outboxIdentityMigrationReady = true
        hasPendingPrivateStorageRecovery = cursorStateNeedsRecovery || connectionStateNeedsRecovery
        hasTransientPrivateStorageFailure = false
    }

    private func heldReceiptIDs(binding: String) throws -> Set<String> {
        #if os(iOS)
        return try backgroundUploader.heldReceiptIDs(binding: binding)
        #else
        return []
        #endif
    }

    private func backgroundOwnsSleepUpload(_ transition: SleepSyncPendingTransition) async -> Bool {
        guard let itemID = transition.outboxItemID else { return false }
        if let retainedBackgroundUploadOwnership {
            return await retainedBackgroundUploadOwnership(itemID, transition.connectionGeneration, transition.receiverBindingID)
        }
        #if os(iOS)
        return backgroundUploader.hasRetainedTaskOwnership(
            itemID: itemID, receiverGeneration: transition.connectionGeneration, receiverBindingID: transition.receiverBindingID
        )
        #else
        return false
        #endif
    }

    private func matchingPendingSleepOutboxItems(
        _ pendingTransition: SleepSyncPendingTransition,
        in outbox: FileOutbox
    ) async throws -> [FileOutboxItem] {
        let items = try outbox.pendingItems()
        let observeRead = observeSleepOutboxPayloadReadForTesting
        return try await SleepSyncValueWork.run {
            try items.compactMap { item in
                if item.id == pendingTransition.outboxItemID { return item }
                guard item.receiverIdentity == pendingTransition.receiverBindingID else { return nil }
                observeRead()
                return try Data(contentsOf: item.fileURL) == pendingTransition.payload ? item : nil
            }
        }
    }

    private func observationOwner(_ binding: String) throws -> FileOutbox.ObservationOwner {
        try FileOutbox.ObservationOwner(
            installationID: pairingStateStore.existingInstallationID(), receiverBindingID: binding
        )
    }

    private func preparePrivateStorageForUploadAdmission() async throws {
        privateStoragePreparations += 1
        defer { privateStoragePreparations -= 1 }
        privateStorageAdmissionReady = false
        try retryPrivateStoreInitialization()
        guard let outbox else {
            throw CompanionPrivateStorageError.outboxUnavailable
        }
        guard let sleepManifestStore else {
            throw CompanionPrivateStorageError.sleepManifestUnavailable
        }
        guard let cursorStore else {
            throw CompanionPrivateStorageError.cursorStoreUnavailable
        }
        // A credential can commit before pending cleanup throws. The binding
        // may already match on retry, so refresh the source on every admission.
        let installationID = try pairingStateStore.loadOrCreateInstallationID()
        let sleepSourceKey = "apple_health.phone.\(installationID.lowercased())"
        self.sleepSourceKey = sleepSourceKey
        try outbox.requireUploadAdmission()
        do {
            try pairingStateStore.prepareObservationOrder(in: outbox, binding: settingsStore.ensureAtomicConnectionRecord())
            missingObservationOrder = nil
        } catch let error as FileOutbox.MissingObservationOrder {
            missingObservationOrder = error
            throw error
        }
        if settingsStore.activeTransport == .directHTTP,
           let receiverBindingID = settingsStore.receiverBindingID {
            let recovery = try sleepOperationSnapshot(store: sleepManifestStore, outbox: outbox)
            let finalizer = OutboxDeliveryCursorFinalizer(
                outbox: outbox,
                cursorStore: cursorStore,
                proofStore: coreLaneUploadProofStore,
                pendingGenerationStore: backgroundSyncStore
            )
            _ = try await withSleepStorageOrigin {
                try await finalizer.finalizeDirectAcknowledgments(
                    receiverBindingID: receiverBindingID,
                    receiverGeneration: recovery.generation,
                    sleepStore: sleepManifestStore,
                    validate: { try self.validateSleepOperationContext(recovery, store: sleepManifestStore, outbox: outbox) }
                )
            }
        }

        var snapshot = try sleepOperationSnapshot(store: sleepManifestStore, outbox: outbox)
        let validate = { @MainActor in
            try self.validateSleepOperation(snapshot, store: sleepManifestStore, outbox: outbox)
        }
        @MainActor func migrationMustWait(for transition: SleepSyncPendingTransition, backgroundOwned: Bool) throws -> Bool {
            try validate()
            if try backgroundOwned || sleepFinalizationHold(in: outbox)?.reason == .proofMissing {
                privateStorageAdmissionReady = true
                refreshPendingOutboxCount()
                return true
            }
            guard try !outbox.hasUncheckedDirectSleepAcknowledgment(for: transition) else {
                throw FileOutboxCursorCheckpointError.pendingCommit
            }
            return false
        }
        var loadedTransition: SleepSyncPendingTransition?
        legacySleepEvidence = nil
        do {
            let manifest = try await sleepManifestStore.loadManifestForSync(validate: validate)
            try validate()
            loadedTransition = try await sleepManifestStore.loadPendingForSync(validate: validate)
            try validate()
            if try outbox.acceptedFinalizationHold()?.reason == .proofMissing {
                var evidence = LegacySleepEvidence.mismatch
                if let pending = loadedTransition, let id = pending.outboxItemID,
                   pending.receiverBindingID == snapshot.binding, pending.connectionGeneration == snapshot.generation,
                   pending.manifest.receiverSettingsGeneration == snapshot.generation,
                   pending.rejectedMinimumResetEpoch == nil,
                   try await SleepSyncValueWork.run({ manifest == pending.manifest }) {
                    evidence = .candidate(id)
                }
                try validate()
                legacySleepEvidence = (snapshot.storage, snapshot.binding, snapshot.generation, evidence)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try validate()
            guard try sleepFinalizationHold(in: outbox)?.reason == .proofMissing else { throw error }
            legacySleepEvidence = (snapshot.storage, snapshot.binding, snapshot.generation, .unreadable)
            loadedTransition = nil
        }
        try validate()
        if try sleepFinalizationHold(in: outbox)?.reason == .proofMissing {
            privateStorageAdmissionReady = true
            refreshPendingOutboxCount()
            return
        }
        if var pendingTransition = loadedTransition {
            if pendingTransition.outboxItemID == nil,
               let item = try await matchingPendingSleepOutboxItems(pendingTransition, in: outbox).first {
                try validate()
                pendingTransition = pendingTransition.assigningOutboxItemID(item.id)
                snapshot.storage = try await withSleepStorageOrigin {
                    try await sleepManifestStore.savePendingForSync(pendingTransition, validate: validate)
                }
                try validate()
                loadedTransition = pendingTransition
            }
            if let rejectedFloor = pendingTransition.rejectedMinimumResetEpoch {
                guard try !outbox.hasUncheckedDirectSleepAcknowledgment(for: pendingTransition) else {
                    throw FileOutboxCursorCheckpointError.pendingCommit
                }
                try await recoverRejectedSleepBaseline(
                    RejectedSleepBaselineOutboxItem(
                        itemID: pendingTransition.outboxItemID ?? "",
                        minimumResetEpoch: rejectedFloor
                    )
                )
                try validateSleepOperationContext(snapshot, store: sleepManifestStore, outbox: outbox)
                privateStorageAdmissionReady = true
                return
            }
            let transition = pendingTransition
            let needsMigration = try await SleepSyncValueWork.run {
                let batch = try JSONDecoder().decode(HealthBridgeBatchV1.self, from: transition.payload)
                return SleepSyncBatchFactory.requiresInstallationSourceMigration(
                    manifest: transition.manifest, pendingBatch: batch, expectedSourceKey: sleepSourceKey
                )
            }
            try validate()
            if needsMigration {
                let matchingItems = try await matchingPendingSleepOutboxItems(
                    pendingTransition,
                    in: outbox
                )
                try validate()
                let owned = await backgroundOwnsSleepUpload(pendingTransition)
                if try migrationMustWait(for: pendingTransition, backgroundOwned: owned) { return }
                _ = try sleepResetEpochStore.reserveEpoch(
                    after: pendingTransition.manifest.baselineResetEpoch ?? 0
                )
                for item in matchingItems {
                    try outbox.invalidateSleep(item, matching: pendingTransition)
                    outbox.noteDiagnosticDelivery(itemID: item.id, outcome: .retired)
                }
                try sleepManifestStore.resetSynchronizationState()
                snapshot.storage = try sleepManifestStore.revisionForSync()
                snapshot.fifo = try outbox.pendingItems()
            }
        }

        if let manifest = try await sleepManifestStore.loadManifestForSync(validate: validate) {
            let needsMigration = try await SleepSyncValueWork.run {
                SleepSyncBatchFactory.requiresInstallationSourceMigration(
                    manifest: manifest, pendingBatch: nil, expectedSourceKey: sleepSourceKey
                )
            }
            try validate()
            if needsMigration {
                if let loadedTransition {
                    let owned = await backgroundOwnsSleepUpload(loadedTransition)
                    if try migrationMustWait(for: loadedTransition, backgroundOwned: owned) { return }
                }
                _ = try sleepResetEpochStore.reserveEpoch(after: manifest.baselineResetEpoch ?? 0)
                try sleepManifestStore.resetSynchronizationState()
                snapshot.storage = try sleepManifestStore.revisionForSync()
            }
        }
        try validate()
        privateStorageAdmissionReady = true
        refreshPendingOutboxCount()
    }

    private func recoverRejectedSleepBaseline(
        _ rejection: RejectedSleepBaselineOutboxItem
    ) async throws {
        privateStorageAdmissionReady = false
        if let expectedGeneration = rejection.expectedGeneration {
            try requireCurrentConnectionGeneration(expectedGeneration)
        }
        guard let outbox else {
            throw CompanionPrivateStorageError.outboxUnavailable
        }
        guard let sleepManifestStore else {
            throw CompanionPrivateStorageError.sleepManifestUnavailable
        }
        let snapshot = try sleepOperationSnapshot(store: sleepManifestStore, outbox: outbox)
        try await withSleepStorageOrigin {
            try await SleepBaselineRejectionRecovery.recover(
                itemID: rejection.itemID,
                minimumResetEpoch: rejection.minimumResetEpoch,
                outbox: outbox,
                manifestStore: sleepManifestStore,
                epochStore: sleepResetEpochStore,
                validate: {
                    try self.validateSleepOperationContext(snapshot, store: sleepManifestStore, outbox: outbox)
                }
            )
        }
        try validateSleepOperationContext(snapshot, store: sleepManifestStore, outbox: outbox)
        privateStorageAdmissionReady = true
        refreshPendingOutboxCount()
    }

    /// Share the deadline across raw and post-ACK collection. Keep a margin
    /// for URLSession ownership persistence if UIKit shortens the lease.
    private func nextInlineDeadline() -> ContinuousClock.Instant? {
        guard let remaining = inlineRemaining, remaining > 0 else { return nil }
        let now = ContinuousClock.now
        guard !requiresHandoff else { return nil }
        let seconds = inlineTimeLimit
        guard seconds >= 1 else { return nil }
        let limit = now.advanced(by: .seconds(seconds))
        let deadline = min(inlineDeadline ?? limit, limit)
        guard deadline > now.advanced(by: .milliseconds(500)) else { return nil }
        inlineDeadline = deadline
        inlineRemaining = remaining - 1
        return deadline
    }

    private func uploadInline(
        _ payload: Data, to url: URL, authority: ReceiverSettingsStore.DirectUploadSnapshot,
        deadline: ContinuousClock.Instant?
    ) async throws -> ReceiverUploadResult {
        #if os(iOS)
        // Join cancellation under the gate before another transport can
        // take ownership, including when the scene leaves during a request.
        let transfer = Task { @MainActor in
            try Task.checkCancellation()
            guard self.canContinueManualDirect, try self.settingsStore.directUploadSnapshot() == authority,
                  self.directOpportunity == nil ? self.directApplicationState().active : !self.requiresHandoff
            else { throw CancellationError() }
            return try await self.receiverClient.upload(payload, to: url, bearerToken: authority.direct.bearerToken, deadline: deadline)
        }
        inlineTransfer = transfer
        defer { inlineTransfer = nil }
        return try await withTaskCancellationHandler {
            try await transfer.value
        } onCancel: { transfer.cancel() }
        #else
        return try await receiverClient.upload(payload, to: url, bearerToken: authority.direct.bearerToken, deadline: deadline)
        #endif
    }

    private func uploadPendingOutbox(
        _ outbox: FileOutbox,
        to target: PayloadDeliveryTarget,
        executionMode: HealthBridgeSyncExecutionMode = .foreground
    ) async throws -> (
        summary: FileOutboxFlushSummary,
        lastDirectUploadResult: ReceiverUploadResult?,
        acceptedDirectItemIDs: Set<String>
    ) {
        let expectedGeneration = target.generation
        try requireCurrentPayloadDeliveryTarget(target)
        if target.route == .mailbox {
            var finalizedOwner: OutboxDeliveryOwnershipV1?
            defer {
                recordNewMailboxFinalization(finalizedOwner, for: target, outbox: outbox)
            }
            do {
                let summary = try await makeProductionMailboxDelivery().deliverPending {
                    finalizedOwner = $0
                }
                try requireCurrentPayloadDeliveryTarget(target)
                let flushSummary = FileOutboxFlushSummary(
                    attemptedCount: summary.attemptedCount,
                    uploadedCount: summary.finalizedCount,
                    failedItemIDs: summary.terminalCount > 0
                        ? ["mailbox_terminal_hold"]
                        : [],
                    failedDescriptions: summary.terminalCount > 0
                        ? ["Receiver rejected a secure mailbox item. Review the connection before retrying."]
                        : [],
                    mailboxDeliveryDiagnosticLine: summary.ackDiagnosticLine
                )
                var completedOperations: Set<MailboxDeliveryOperation> = [.manualDelivery]
                if let write = pendingMailboxCheckpointWrite,
                   write.canRetry(from: backgroundSyncStore.mailboxAckScanCheckpoint(
                       receiverGeneration: expectedGeneration
                   )) {
                    do {
                        try backgroundSyncStore.persistMailboxAckScanCheckpoint(
                            write.checkpoint, receiverGeneration: expectedGeneration
                        )
                        completedOperations.insert(.persistScanCheckpoint)
                    } catch {
                        publishMailboxDeliverySummary(
                            flushSummary.mailboxDeliveryDiagnosticLine, finalizedItemIDs: summary.finalizedItemIDs,
                            completedOperations: completedOperations
                        )
                        throw write
                    }
                }
                publishMailboxDeliverySummary(
                    flushSummary.mailboxDeliveryDiagnosticLine, finalizedItemIDs: summary.finalizedItemIDs,
                    completedOperations: completedOperations
                )
                return (
                    summary: flushSummary,
                    lastDirectUploadResult: nil,
                    acceptedDirectItemIDs: []
                )
            } catch let cancellation as CancellationError {
                throw cancellation
            } catch {
                try requireCurrentPayloadDeliveryTarget(target)
                publishMailboxDeliveryFailure(error, generation: expectedGeneration, operation: .manualDelivery)
                throw error
            }
        }
        guard case .directHTTP(let url) = target.route,
              let authority = try settingsStore.directUploadSnapshot(),
              authority.generation == expectedGeneration, authority.binding == target.bindingID,
              authority.direct.receiverURLString == url.absoluteString else { throw CancellationError() }
        let receiverIdentity = target.bindingID
        guard let cursorStore else {
            throw CompanionPrivateStorageError.cursorStoreUnavailable
        }
        try await preparePendingNutrition(outbox)
        let cursorFinalizer = OutboxDeliveryCursorFinalizer(
            outbox: outbox,
            cursorStore: cursorStore,
            proofStore: coreLaneUploadProofStore,
            pendingGenerationStore: backgroundSyncStore
        )
        if let sleepManifestStore {
            _ = try await withSleepStorageOrigin {
                try await cursorFinalizer.finalizeDirectAcknowledgments(
                    receiverBindingID: receiverIdentity, receiverGeneration: expectedGeneration,
                    sleepStore: sleepManifestStore,
                    validate: { try self.requireCurrentPayloadDeliveryTarget(target) }
                )
            }
        } else {
            _ = try cursorFinalizer.finalizeDirectAcknowledgments(receiverBindingID: receiverIdentity)
        }
        let allPending = try outbox.uploadablePendingItems(for: receiverIdentity)
        let hasNutrition = try outbox.containsPreparedNutrition(in: allPending)
        if hasNutrition, executionMode == .automatic, !hasCapabilityBudget { throw CancellationError() }
        let support = hasNutrition ? try await refreshNutritionSupport() : NutritionSupport.unknown
        try requireCurrentConnectionGeneration(expectedGeneration)
        guard self.outbox === outbox, terminalPayloadActionAdmissionIsOpen,
              try outbox.uploadablePendingItems(for: receiverIdentity) == allPending else {
            throw CancellationError()
        }
        let receiptIDs = try heldReceiptIDs(binding: receiverIdentity)
        if manualDirectForeground != nil, !receiptIDs.isEmpty { manualDirectReceiptHeld = true }
        let heldFiles = receiptIDs.intersection(allPending.map(\.id))
        let holdsMissingSleep = receiptIDs != heldFiles
        var protectedIDs = retainedOwners.union(heldFiles)
        #if os(iOS)
        if hasNutrition {
            for item in allPending where backgroundUploader.hasRetainedTaskOwnership(
                itemID: item.id, receiverGeneration: expectedGeneration, receiverBindingID: receiverIdentity
            ) { protectedIDs.insert(item.id) }
        }
        #endif
        var pendingItems = (hasNutrition
            ? try outbox.nutritionCompatibleItems(for: receiverIdentity, support: support,
                                                 protectedItemIDs: protectedIDs, directGeneration: expectedGeneration)
            : allPending)[...]
        let admittedNutritionItemIDs = hasNutrition ? Set(allPending.map(\.id)) : nil
        var attemptedCount = 0
        var acceptedDirectItemIDs: Set<String> = []
        var failedItemIDs: [String] = []
        var failedDescriptions: [String] = []
        var lastDirectUploadResult: ReceiverUploadResult?
        while !pendingItems.isEmpty {
            let item: FileOutboxItem
            let first = pendingItems[pendingItems.startIndex]
            if try executionMode == .automatic || !receiptIDs.isEmpty || outbox.exceedsDirectLimit(first) {
                guard let next = try outbox.directUploadWindow(
                    Array(pendingItems), generation: expectedGeneration, owned: protectedIDs, limit: 1, now: directRetryNow(),
                    beforeNutritionSelection: allPending
                ).first else {
                    if executionMode == .foreground && receiptIDs.isEmpty { throw BatchSizeError.oversizedPendingUpload }
                    break
                }
                if holdsMissingSleep, try outbox.preparedNutritionPayload(for: next)?.mayContainSleep != false { break }
                item = next
            } else {
                item = first
            }
            try requireCurrentPayloadDeliveryTarget(target)
            try outbox.requireUploadAdmission()
            var transportBackedOff = false
            do {
                let prepared = try outbox.preparedNutritionPayload(for: item)
                let payload = try outbox.payloadForDirectLease(item, generation: expectedGeneration)
                let sleepInput: (store: any SleepSyncManifestStoring, snapshot: SleepOperationSnapshot)?
                if prepared?.mayContainSleep != false {
                    guard let store = sleepManifestStore else {
                        throw CompanionPrivateStorageError.sleepManifestUnavailable
                    }
                    let snapshot = try sleepOperationSnapshot(
                        store: store, outbox: outbox, automatic: executionMode == .automatic
                    )
                    guard snapshot.fifo.contains(item) else { throw CancellationError() }
                    sleepInput = (store, snapshot)
                } else {
                    sleepInput = nil
                }
                let deadline = executionMode == .automatic ? nextInlineDeadline() : nil
                if executionMode == .automatic, inlineRemaining != nil, deadline == nil { break }
                attemptedCount += 1
                if !taskUIPublicationIsSuppressed { inlineUploadActive = true }
                defer { inlineUploadActive = false }
                outbox.automaticSyncDiagnosticStore.noteResume(item.id, file: item.fileURL)
                let started = ContinuousClock.now
                func recordCallback(status: Int?) -> ContinuousClock.Instant {
                    let instant = ContinuousClock.now
                    outbox.automaticSyncDiagnosticStore.updateStage(item.id) {
                        $0.callback(status: status, metrics: nil, now: Date(),
                                    resumeToCallbackMS: AutomaticSyncStageTiming.elapsed(since: started, until: instant))
                    }
                    return instant
                }
                do {
                    lastDirectUploadResult = try await uploadInline(
                        payload, to: url, authority: authority, deadline: deadline
                    )
                } catch {
                    // Keep response bytes and error descriptions out of the local timing record.
                    let status: Int?
                    var sleepConflict = false
                    switch error {
                    case ReceiverClientError.unsuccessfulStatusCode(let code, _): status = code
                    case ReceiverClientError.sleepBaselineResetEpochConflict:
                        status = 409
                        sleepConflict = true
                    default: status = nil
                    }
                    _ = recordCallback(status: status)
                    if hasNutrition, status == nil, self.outbox === outbox,
                       settingsStore.receiverSettingsGenerationToken == expectedGeneration {
                        try outbox.preserveUnconfirmedParent(
                            itemID: item.id, binding: receiverIdentity, generation: expectedGeneration
                        )
                    }
                    if executionMode == .automatic || status == 413, !Task.isCancelled, !(error is CancellationError),
                       (error as? URLError)?.code != .cancelled,
                       !sleepConflict {
                        outbox.automaticSyncDiagnosticDraft?.noteTransportFailure()
                        try requireCurrentPayloadDeliveryTarget(target)
                        try outbox.recordDirectFailure(
                            itemID: item.id, generation: expectedGeneration, status: status, now: directRetryNow()
                        )
                        transportBackedOff = executionMode == .automatic
                    }
                    throw error
                }
                let callback = recordCallback(status: lastDirectUploadResult?.statusCode)
                let validateAcceptedPayload = { @MainActor in
                    guard try outbox.preparedNutritionPayload(for: item)?.revision == prepared?.revision,
                          try Data(contentsOf: item.fileURL) == payload else {
                        throw CancellationError()
                    }
                }
                let recordAcceptance = { @MainActor in
                    outbox.automaticSyncDiagnosticStore.updateStage(item.id) {
                        $0.stage = .accepted
                        $0.callbackToAcceptanceMS = AutomaticSyncStageTiming.elapsed(since: callback)
                    }
                    self.recordAcceptedTransfer(
                        bindingID: receiverIdentity, generation: expectedGeneration, evidenceKind: .directResponse
                    )
                }
                if let (store, snapshot) = sleepInput {
                    let validateAcceptedOwner = { @MainActor in
                        try self.requireCurrentAcceptedDirectTarget(target)
                        // A reservation excludes new work without revoking a response
                        // whose committed authority is still current.
                        try self.validateSleepOperationAuthority(snapshot, store: store, outbox: outbox)
                    }
                    // Join the response commit under the transfer gate even if Cancel Sync stops the caller.
                    _ = try await Task { @MainActor in
                        try validateAcceptedOwner()
                        guard try store.revisionForSync() == snapshot.storage else { throw CancellationError() }
                        return try await withSleepStorageOrigin {
                            try await cursorFinalizer.recordDirectReceiverAcceptanceForSync(
                                descriptor: DirectUploadCompletionDescriptor(
                                    itemID: item.id, receiverGeneration: expectedGeneration,
                                    receiverBindingID: receiverIdentity
                                ),
                                sleepStore: store,
                                acceptedSleepRevision: snapshot.storage,
                                validate: validateAcceptedOwner,
                                validatePending: {
                                    // A new tail is outside this accepted FIFO snapshot.
                                    // No existing entry may move, disappear, or change owner.
                                    guard try outbox.pendingItems().starts(with: snapshot.fifo) else {
                                        throw CancellationError()
                                    }
                                    try validateAcceptedPayload()
                                }, onNewAcceptance: recordAcceptance
                            )
                        }
                    }.value
                } else {
                    try requireCurrentAcceptedDirectTarget(target)
                    guard self.outbox === outbox, try outbox.pendingItem(id: item.id) == item else {
                        throw CancellationError()
                    }
                    try validateAcceptedPayload()
                    _ = try cursorFinalizer.recordDirectReceiverAcceptance(
                        itemID: item.id, receiverBindingID: receiverIdentity, sleepChecked: true,
                        onNewAcceptance: recordAcceptance
                    )
                }
                outbox.noteDiagnosticFinalization(item.id, callback: callback)
                outbox.noteDiagnosticDelivery(itemID: item.id, outcome: .accepted)
                acceptedDirectItemIDs.insert(item.id)
            } catch let cancellation as CancellationError {
                outbox.noteDiagnosticDelivery(itemID: item.id, outcome: .cancelled)
                if executionMode == .automatic {
                    noteBackgroundAutomaticSyncFailure(
                        stage: .transport, error: cancellation, executionMode: executionMode
                    )
                }
                throw cancellation
            } catch let failure as SleepStorageOperationFailure {
                noteBackgroundAutomaticSyncFailure(
                    stage: .store, error: failure, executionMode: executionMode
                )
                throw failure
            } catch ReceiverClientError.sleepBaselineResetEpochConflict(let minimumResetEpoch) {
                try requireCurrentPayloadDeliveryTarget(target)
                throw RejectedSleepBaselineOutboxItem(
                    itemID: item.id,
                    minimumResetEpoch: minimumResetEpoch,
                    expectedGeneration: expectedGeneration
                )
            } catch {
                outbox.noteDiagnosticDelivery(itemID: item.id, outcome: .failed)
                failedItemIDs.append(item.id)
                failedDescriptions.append(describe(error))
                if transportBackedOff, attemptedCount < 24 { continue }
                break
            }
            // The admitted slice excludes held files and any newly appended tail.
            // Refresh just the displayed total after acceptance, before the next request.
            if !taskUIPublicationIsSuppressed, self.outbox === outbox, let count = trustedPendingOutboxCount() {
                pendingOutboxCount = count
            }
            if let admittedNutritionItemIDs {
                // The first selection prepared these owners. Re-evaluate their
                // ordering after ACK without admitting or decoding a cold tail.
                pendingItems = try outbox.preparedNutritionItems(
                    for: receiverIdentity, support: support, admittedItemIDs: admittedNutritionItemIDs,
                    protectedItemIDs: protectedIDs, mailbox: false
                )[...]
            } else {
                pendingItems.removeAll { $0.id == item.id }
            }
        }
        try requireCurrentPayloadDeliveryTarget(target)
        return (
            summary: FileOutboxFlushSummary(
                attemptedCount: attemptedCount,
                uploadedCount: acceptedDirectItemIDs.count,
                failedItemIDs: failedItemIDs,
                failedDescriptions: failedDescriptions
            ),
            lastDirectUploadResult: lastDirectUploadResult,
            acceptedDirectItemIDs: acceptedDirectItemIDs
        )
    }

    private func recordNewMailboxFinalization(
        _ ownership: OutboxDeliveryOwnershipV1?,
        for target: PayloadDeliveryTarget?,
        outbox deliveryOutbox: FileOutbox?
    ) {
        // A completed transition survives unrelated delivery failures, but only
        // this still-live opportunity may attribute it to the captured receiver.
        guard let ownership, let target, target.route == .mailbox,
              let deliveryOutbox, outbox === deliveryOutbox,
              ownership.receiverBindingID == target.bindingID,
              ownership.receiverGeneration == target.generation,
              (try? currentPayloadDeliveryTarget()) == target,
              (try? deliveryOutbox.requireUploadAdmission()) != nil else { return }
        recordAcceptedTransfer(
            bindingID: target.bindingID, generation: target.generation, evidenceKind: .mailboxCommit
        )
    }

    private func makeProductionMailboxDelivery() throws -> ProductionMailboxDelivery {
        if let productionMailboxDelivery {
            return try productionMailboxDelivery()
        }
        guard let outbox else {
            throw CompanionPrivateStorageError.outboxUnavailable
        }
        guard let cursorStore else {
            throw CompanionPrivateStorageError.cursorStoreUnavailable
        }
        return ProductionMailboxDelivery(
            settingsStore: settingsStore,
            outbox: outbox,
            cursorStore: cursorStore,
            proofStore: coreLaneUploadProofStore,
            pendingGenerationStore: backgroundSyncStore,
            sleepStore: sleepManifestStore,
            receiverClient: receiverClient
        )
    }

    private var currentMailboxDeliveryFailures: [MailboxDeliveryDiagnosticLine] {
        let generation = settingsStore.receiverSettingsGenerationToken
        return mailboxDeliveryDiagnosticLines.filter { $0.failureGeneration == generation }
    }

    private var hasPendingManualMailboxRetry: Bool {
        usesMailboxTransport && currentMailboxDeliveryFailures.contains { failure in
            switch failure.scope {
            case .operation(.manualDelivery), .operation(.persistScanCheckpoint), .item:
                return true
            default:
                return false
            }
        }
    }

    private var pendingMailboxCheckpointWrite: MailboxAckCheckpointWrite? {
        currentMailboxDeliveryFailures.last { $0.checkpointWrite != nil }?.checkpointWrite
    }

    private func recoveredMailboxFailureIDs(
        _ failures: [MailboxDeliveryDiagnosticLine]
    ) -> Set<String> {
        guard usesMailboxTransport, let outbox, let bindingID = settingsStore.receiverBindingID else { return [] }
        let generation = settingsStore.receiverSettingsGenerationToken
        var expected: [String: OutboxDeliveryOwnershipV1] = [:]
        for failure in failures {
            guard case .item(let itemID) = failure.scope, let ownership = failure.itemOwnership,
                  ownership.receiverBindingID == bindingID, ownership.receiverGeneration == generation else { continue }
            expected[itemID] = ownership
        }
        guard !expected.isEmpty else { return [] }
        return (try? outbox.recoveredMailboxFinalizationIDs(matching: expected)) ?? []
    }

    private func mailboxCheckpointWrite(
        startingCheckpoint: String?, nextCheckpoint: String?, generation: String
    ) -> MailboxAckCheckpointWrite? {
        let current = backgroundSyncStore.mailboxAckScanCheckpoint(receiverGeneration: generation)
        if let nextCheckpoint {
            guard current == startingCheckpoint else { return nil }
            return MailboxAckCheckpointWrite(startingCheckpoint: startingCheckpoint, checkpoint: nextCheckpoint)
        }
        if let retry = pendingMailboxCheckpointWrite, retry.canRetry(from: current) {
            return retry
        }
        return nil
    }

    @discardableResult
    private func publishMailboxDeliveryFailure(
        _ error: Error, generation: String, operation: MailboxDeliveryOperation? = nil,
        completedOperations: Set<MailboxDeliveryOperation> = []
    ) -> String {
        let diagnostic = MailboxDeliveryDiagnosticLine.failure(
            for: error, generation: generation, operation: operation
        )
        let earlier = currentMailboxDeliveryFailures.filter { $0.scope != diagnostic.scope }
        // A delivery pass can commit an earlier item and then throw before returning a summary.
        let recovered = recoveredMailboxFailureIDs(earlier)
        mailboxDeliveryDiagnosticLines = earlier.filter {
            if case .item(let itemID) = $0.scope { return !recovered.contains(itemID) }
            if case .operation(let op) = $0.scope { return !completedOperations.contains(op) }
            return true
        } + [diagnostic]
        return diagnostic.message
    }

    private func publishMailboxDeliverySummary(
        _ message: String, finalizedItemIDs: Set<String>, completedOperations: Set<MailboxDeliveryOperation>
    ) {
        let failures = currentMailboxDeliveryFailures
        let recovered = recoveredMailboxFailureIDs(failures)
        let unresolved = failures.filter { diagnostic in
            switch diagnostic.scope {
            case .item(let itemID):
                if diagnostic.itemOwnership != nil { return !recovered.contains(itemID) }
                return !finalizedItemIDs.contains(itemID)
            case .operation(let operation):
                return !completedOperations.contains(operation)
            case .unattributed, nil:
                return true
            }
        }
        mailboxDeliveryDiagnosticLines = unresolved.isEmpty ? [.summary(message)] : unresolved
    }

    private static func mailboxDeliveryMessage(
        _ summary: ProductionMailboxDeliverySummary,
        pendingCount: Int
    ) -> String {
        if summary.terminalCount > 0 {
            return "Receiver rejected \(summary.terminalCount) secure mailbox item(s). Review the connection before retrying. Pending: \(pendingCount)."
        }
        return "Secure mailbox delivery attempted \(summary.attemptedCount), confirmed \(summary.finalizedCount), waiting for receiver confirmation \(summary.waitingCount)."
    }

    private static func mailboxBackgroundDeliveryMessage(
        _ summary: ProductionMailboxBackgroundDeliverySummary,
        pendingCount: Int
    ) -> String {
        if summary.terminalCount > 0 {
            return "Receiver rejected a secure mailbox item. Review the connection before retrying. Pending: \(pendingCount)."
        }
        switch summary.phase {
        case .none:
            return "Secure mailbox background delivery found no queued work."
        case .publishFIFOHead:
            return "Secure mailbox background delivery advanced one queued item. Waiting for receiver confirmation: \(pendingCount)."
        case .reconcileFIFOHeadAcknowledgment:
            return "Secure mailbox background acknowledgment phase confirmed \(summary.finalizedCount) item(s). Waiting: \(pendingCount)."
        }
    }

    private func preparePendingNutrition(_ outbox: FileOutbox) async throws {
        let generation = settingsStore.receiverSettingsGenerationToken
        let binding = settingsStore.receiverBindingID
        let url = settingsStore.receiverURLString
        let retry = bootstrapRetryGeneration
        try await outbox.prepareNutritionCompatibility {
            try self.requireCurrentConnectionGeneration(generation)
            guard self.outbox === outbox, self.terminalPayloadActionAdmissionIsOpen,
                  self.settingsStore.receiverBindingID == binding,
                  self.settingsStore.receiverURLString == url,
                  self.bootstrapRetryGeneration == retry else { throw CancellationError() }
        }
    }

    private struct SleepOperationSnapshot {
        let generation: String
        let binding: String?
        let url: String
        let retryGeneration: UInt64
        let preferenceGeneration: UInt64
        let recovery: Bool
        let terminalRequest: Bool
        let publicationSuppressed: Bool
        let admissionOpen: Bool
        let automatic: Bool
        var storage: SleepSyncStorageRevision
        var fifo: [FileOutboxItem]
    }

    private func sleepOperationSnapshot(
        store: SleepSyncManifestStoring,
        outbox: FileOutbox,
        automatic: Bool = false
    ) throws -> SleepOperationSnapshot {
        SleepOperationSnapshot(
            generation: settingsStore.receiverSettingsGenerationToken,
            binding: settingsStore.receiverBindingID,
            url: settingsStore.receiverURLString,
            retryGeneration: bootstrapRetryGeneration,
            preferenceGeneration: backgroundSyncPreferenceGeneration,
            recovery: terminalRecoveryRequestIsActive,
            terminalRequest: terminalTransitionRequestIsActive,
            publicationSuppressed: taskUIPublicationIsSuppressed,
            admissionOpen: connectionTerminalBarrier.admissionIsOpen,
            automatic: automatic,
            storage: try store.revisionForSync(),
            fifo: try outbox.pendingItems()
        )
    }

    private func validateSleepOperationContext(
        _ snapshot: SleepOperationSnapshot,
        store: SleepSyncManifestStoring,
        outbox: FileOutbox
    ) throws {
        guard terminalTransitionRequestIsActive == snapshot.terminalRequest,
              backgroundSyncPreferenceGeneration == snapshot.preferenceGeneration,
              !snapshot.automatic || backgroundSyncEnabled else {
            throw CancellationError()
        }
        try validateSleepOperationAuthority(snapshot, store: store, outbox: outbox)
    }

    private func validateSleepOperationAuthority(
        _ snapshot: SleepOperationSnapshot,
        store: SleepSyncManifestStoring,
        outbox: FileOutbox
    ) throws {
        try Task.checkCancellation()
        guard sleepManifestStore === store, self.outbox === outbox,
              settingsStore.receiverSettingsGenerationToken == snapshot.generation,
              settingsStore.receiverBindingID == snapshot.binding,
              settingsStore.receiverURLString == snapshot.url,
              bootstrapRetryGeneration == snapshot.retryGeneration,
              terminalRecoveryRequestIsActive == snapshot.recovery,
              taskUIPublicationIsSuppressed == snapshot.publicationSuppressed,
              connectionTerminalBarrier.admissionIsOpen == snapshot.admissionOpen else { throw CancellationError() }
        try outbox.requireUploadAdmission()
    }

    private func validateSleepOperation(
        _ snapshot: SleepOperationSnapshot,
        store: SleepSyncManifestStoring,
        outbox: FileOutbox
    ) throws {
        try validateSleepOperationContext(snapshot, store: store, outbox: outbox)
        guard try store.revisionForSync() == snapshot.storage,
              try outbox.pendingItems() == snapshot.fifo else { throw CancellationError() }
    }

    private static func sleepStorageMayNeedRecovery(
        in store: SleepSyncManifestStoring?
    ) -> Bool {
        store?.recoveryMayBeNeeded ?? true
    }

    private func sleepStorageMayNeedRecovery() -> Bool {
        Self.sleepStorageMayNeedRecovery(in: sleepManifestStore)
    }

    private func trustedPendingOutboxCount() -> Int? {
        guard let outbox else { return nil }
        return try? outbox.pendingQueueSnapshot().count
    }

    private func sleepFinalizationHold(in outbox: FileOutbox) throws -> AcceptedFinalizationHold? {
        do {
            let hold = try outbox.acceptedFinalizationHold()
            if !taskUIPublicationIsSuppressed, hold != acceptedFinalizationHold {
                acceptedFinalizationHold = hold
            }
            guard hold?.affectedTypeCodes.contains(HealthBridgeHealthType.sleepAnalysis.typeCode) == true else {
                return nil
            }
            return hold
        } catch {
            if !taskUIPublicationIsSuppressed { acceptedFinalizationHold = nil }
            throw error
        }
    }

    private func refreshPendingOutboxCount() {
        guard !taskUIPublicationIsSuppressed else { return }
        do {
            let queue = try outbox?.pendingQueueSnapshot() ?? (items: [], count: 0)
            let generation = settingsStore.receiverSettingsGenerationToken
            hasPublishedMailboxItem = usesMailboxTransport && queue.items.contains { item in
                guard let state = item.deliveryState, state.ownership?.receiverGeneration == generation else {
                    return false
                }
                return state.phase == .published || state.phase == .providerObserved
            }
            pendingOutboxCount = queue.count
            refreshBackgroundActivity(pendingItems: queue.items)
            acceptedFinalizationHold = try outbox?.acceptedFinalizationHold()
        } catch FileOutboxCompatibilityError.unverifiedDirectLedger {
            privateStorageAdmissionReady = false
            automaticSyncRuntime?.suspendUploadAdmission()
            noteDirectHold(.legacyLedger)
        } catch {
            outbox = nil
            privateStorageAdmissionReady = false
            hasPublishedMailboxItem = false
            pendingOutboxCount = 0
            acceptedFinalizationHold = nil
            hasPendingSleepTransition = sleepStorageMayNeedRecovery()
            hasPendingOutboxDeletion = true
            return
        }
        hasPendingSleepTransition = sleepStorageMayNeedRecovery()
        hasPendingOutboxDeletion = outbox?.destructiveRecoveryIsRequested ?? true
    }

    // Local restoration only: no provider lookup, key creation or delivery.
    // HTTP-backed connections retain their existing admission path.
    private static func validatedMailboxBindingID(
        settingsStore: ReceiverSettingsStore,
        mailboxKeyStore: MailboxKeyStore,
        bearerToken: String
    ) throws -> String? {
        guard !receiverSettingsAreComplete(
            urlString: settingsStore.receiverURLString,
            bearerToken: bearerToken
        ) else { return nil }
        let generation = settingsStore.receiverSettingsGeneration
        // currentConnectionRecordV2 validates canonical storage, identity keys,
        // binding and the matching active transport configuration.
        guard let record = try settingsStore.currentConnectionRecordV2(),
              record.activation == .paired(activeTransport: .mailbox),
              case .available(let identity) = record.mailboxIdentity else {
            return nil
        }
        let keys = try mailboxKeyStore.publicSummary()
        guard keys.state == .active,
              keys.signingKeyID == identity.deviceSigningKeyID,
              keys.agreementKeyID == identity.deviceAgreementKeyID,
              record.localScope.bindingID == identity.opaqueBinding else {
            throw ProductionMailboxDeliveryError.invalidIdentity
        }
        guard record.localScope.generation == generation,
              settingsStore.receiverSettingsGeneration == generation,
              settingsStore.receiverBindingID == record.localScope.bindingID else {
            throw ReceiverSettingsGenerationError.staleGeneration
        }
        return record.localScope.bindingID
    }

    private static func receiverSettingsAreComplete(
        urlString: String,
        bearerToken: String
    ) -> Bool {
        URL(string: urlString) != nil
            && !bearerToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func makeDefaultOutbox() -> FileOutbox? {
        guard let directory = defaultOutboxDirectoryURL() else { return nil }
        return try? FileOutbox(directory: directory)
    }

    private static func defaultOutboxDirectoryURL() -> URL? {
        guard let baseURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        return baseURL
            .appendingPathComponent("HealthBridgeCompanion", isDirectory: true)
            .appendingPathComponent("Outbox", isDirectory: true)
    }

    private static func makeDefaultCursorStore() -> FileSyncCursorStore? {
        guard let fileURL = defaultCursorStoreFileURL() else { return nil }
        return try? FileSyncCursorStore(fileURL: fileURL)
    }

    private static func defaultCursorStoreFileURL() -> URL? {
        guard let baseURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        return baseURL
            .appendingPathComponent("HealthBridgeCompanion", isDirectory: true)
            .appendingPathComponent("sync-cursors.json")
    }

    private static func makeDefaultSleepManifestStore() -> FileSleepSyncManifestStore? {
        guard let fileURL = defaultSleepManifestFileURL() else { return nil }
        return try? FileSleepSyncManifestStore(fileURL: fileURL)
    }

    private static func defaultSleepManifestFileURL() -> URL? {
        guard let baseURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        return baseURL
            .appendingPathComponent("HealthBridgeCompanion", isDirectory: true)
            .appendingPathComponent("sleep-sync-manifest-v1.json")
    }

    private static var backgroundDateFormatter: ISO8601DateFormatter {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter
    }

    private static func backgroundRuntimeSummary() -> String {
        #if os(iOS)
        let refreshStatus: String
        switch UIApplication.shared.backgroundRefreshStatus {
        case .available:
            refreshStatus = "available"
        case .denied:
            refreshStatus = "denied"
        case .restricted:
            refreshStatus = "restricted"
        @unknown default:
            refreshStatus = "unknown"
        }
        return "backgroundRefreshStatus=\(refreshStatus), lowPowerMode=\(ProcessInfo.processInfo.isLowPowerModeEnabled)"
        #else
        return "backgroundRefreshStatus=unavailable, lowPowerMode=unavailable"
        #endif
    }

    private static func describeBackgroundSync(_ store: BackgroundSyncSettingsStore) -> String {
        guard store.isEnabled else {
            return "Eventual background sync is off. Foreground sync still works."
        }
        if let lastRun = store.lastRun {
            return "Eventual background sync enabled. \(lastRun.userVisibleSummary)"
        }
        return "Eventual background sync enabled. iOS will decide when the first refresh window runs."
    }

    private static func firstFailureSentence(_ summary: FileOutboxFlushSummary) -> String {
        guard let firstFailure = summary.failedDescriptions.first, !firstFailure.isEmpty else {
            return ""
        }
        return "First failure: \(firstFailure)."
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

    private static func backgroundRefreshDiagnosticSummary(
        baseSummary: String,
        uploadedRecordFlags: [String: Bool],
        failures: [String: String?]
    ) -> String {
        let orderedLanes = ["steps", "daily_activity", "workouts", "sleep"]
        let uploadParts = orderedLanes.compactMap { lane -> String? in
            guard let uploadedRecords = uploadedRecordFlags[lane] else { return nil }
            return "\(lane)=\(uploadedRecords ? "records" : "no_records")"
        }
        let failureParts = orderedLanes.compactMap { lane -> String? in
            guard let detail = failures[lane] ?? nil, !detail.isEmpty else { return nil }
            return "\(lane): \(detail)"
        }
        var parts: [String] = []
        if !uploadParts.isEmpty {
            parts.append("uploads: \(uploadParts.joined(separator: ", "))")
        }
        if !failureParts.isEmpty {
            parts.append("failures: \(failureParts.joined(separator: "; "))")
        }
        guard !parts.isEmpty else { return baseSummary }
        return baseSummary + " Diagnostics: " + parts.joined(separator: ". ") + "."
    }

    private enum ErrorContext {
        case healthPermission
    }

    private static func userFriendlyErrorMessage(from diagnostic: String, context: ErrorContext) -> String {
        let message = diagnostic.lowercased()
        switch context {
        case .healthPermission:
            if message.contains("healthkit") || message.contains("apple health") {
                return "Apple Health permission could not be opened. Try again."
            }
            return "Permission request failed. Try again."
        }
    }

    private func utcCalendar() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = Locale(identifier: "en_US_POSIX")
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        return calendar
    }

    private func skippedAdditionalMetricsMessage(_ descriptions: [String]) -> String {
        let visibleDescriptions = Array(descriptions.prefix(3))
        let suffix = descriptions.count > visibleDescriptions.count
            ? " +\(descriptions.count - visibleDescriptions.count) more"
            : ""
        let detail = visibleDescriptions.isEmpty ? "not readable on this iPhone" : visibleDescriptions.joined(separator: ", ")
        return "Some supported metrics were skipped: \(detail)\(suffix). Sync continued."
    }

    private func supportedMetricSkipReason(_ error: Error) -> String {
        let nsError = error as NSError
        let message = error.localizedDescription.lowercased()
        if message.contains("not authorized") || message.contains("denied") || message.contains("authorization") {
            return "not allowed in Apple Health"
        }
        if message.contains("protected") || message.contains("locked") {
            return "iPhone locked"
        }
        if nsError.domain.lowercased().contains("healthkit") {
            return "not readable on this iPhone"
        }
        return "not readable on this iPhone"
    }

    private func describe(_ error: Error) -> String {
        if let sizeError = error as? BatchSizeError { return sizeError.localizedDescription }
        if let missing = error as? FileOutbox.MissingObservationOrder { return missing.localizedDescription }
        if let pairing = error as? ReceiverPairingStateError { return pairing.localizedDescription }
        if let compatibility = error as? FileOutboxCompatibilityError { return compatibility.localizedDescription }
        if error is MailboxAckCheckpointWrite {
            return describe(BackgroundSyncSettingsStoreError.persistenceFailed)
        }
        if let mailboxError = error as? ProductionMailboxItemDeliveryError {
            return describe(mailboxError.phase)
        }
        if error is SleepStorageOperationFailure {
            return "Private Sleep synchronization state could not be persisted. Retry when private storage is available."
        }
        if let preflightError = error as? ReceiverPairingPreflightError {
            switch preflightError {
            case .mailboxKey(let failure):
                switch failure {
                case .keyMaterialLost:
                    return "Mailbox connection key material is unreadable or incomplete. | domain=ReceiverPairingPreflightError | code=mailbox_key_lost"
                case .keysRevoked:
                    return "Mailbox connection key material is revoked. | domain=ReceiverPairingPreflightError | code=mailbox_key_revoked"
                case .staleIdentity:
                    return "Mailbox connection key identity is stale. | domain=ReceiverPairingPreflightError | code=mailbox_key_stale_identity"
                case .malformedState:
                    return "Mailbox connection key state is malformed. | domain=ReceiverPairingPreflightError | code=mailbox_key_malformed"
                case .rollbackDetected:
                    return "Mailbox connection key rollback protection rejected the stored state. | domain=ReceiverPairingPreflightError | code=mailbox_key_rollback_detected"
                case .keychainLocked:
                    return "Mailbox connection key is unavailable while this iPhone is locked. | domain=ReceiverPairingPreflightError | code=mailbox_key_locked"
                case .keychainAccessDenied:
                    return "Mailbox connection key access was denied. | domain=ReceiverPairingPreflightError | code=mailbox_key_access_denied"
                case .keychainUnavailable:
                    return "Mailbox connection key storage is unavailable. | domain=ReceiverPairingPreflightError | code=mailbox_key_unavailable"
                }
            }
        }
        if let recoveryError = error as? MailboxKeyRecoveryError {
            switch recoveryError {
            case .receiverActivationNotUnpaired:
                return "Recovery requires an unpaired receiver activation."
            case .pairingOrTerminalTransitionPending:
                return "Recovery requires pairing and connection transitions to be clear."
            case .outboxStatusUnavailable:
                return "Recovery requires readable queued-upload status."
            case .outboxNotEmpty:
                return "Recovery requires an empty queued-upload store."
            case .operationActive:
                return "Recovery requires pairing and sync operations to be idle."
            case .lifecycleNotLost:
                return "Recovery is allowed only when mailbox connection key material is provably lost."
            }
        }
        if let barrierError = error as? ReceiverPairingCommitBarrierError {
            let detail: String
            switch barrierError {
            case .cancelled:
                detail = "Pairing commit was cancelled."
            case .generationInvalidationFailed:
                detail = "Saved connection generation could not be advanced."
            case .backgroundPayloadCancellationNotFinalized:
                detail = "Background upload cleanup is incomplete."
            case .outboxUnavailable:
                detail = "Queued-upload storage is unavailable."
            case .outboxUnreadable:
                detail = "Queued-upload storage could not be read."
            case .outboxIdentityAdmissionNotReady:
                detail = "Queued-upload identity admission is not ready."
            case .outboxNotEmpty:
                detail = acceptedFinalizationRecoveryMessage ?? "Queued uploads remain pending."
            case .outboxClearIntentActive:
                detail = "Queued-upload deletion is still pending."
            }
            return "\(detail) | domain=ReceiverPairingCommitBarrierError | code=\(barrierError.rawValue)"
        }
        if let receiverError = error as? ReceiverClientError {
            switch receiverError {
            case .emptyBearerToken:
                return "Connection key is missing. | domain=ReceiverClientError | code=missing_key"
            case .nonHTTPResponse:
                return "Health Bridge returned a non-HTTP response. | domain=ReceiverClientError | code=non_http_response"
            case .sleepBaselineResetEpochConflict(let minimumResetEpoch):
                return "Health Bridge requires a Sleep reset epoch above \(minimumResetEpoch). | domain=ReceiverClientError | code=sleep_epoch_conflict"
            case .unsuccessfulStatusCode(let statusCode, _):
                if statusCode == 401 {
                    return "Health Bridge rejected the saved connection key. Reconnect from a fresh setup link. | domain=ReceiverClientError | code=http_401"
                }
                if statusCode == 403 {
                    return "Health Bridge refused this saved connection. Reconnect from setup link or check server access. | domain=ReceiverClientError | code=http_403"
                }
                return "Health Bridge returned HTTP \(statusCode). | domain=ReceiverClientError | code=http_\(statusCode)"
            }
        }
        if let outboxError = error as? ReceiverOutboxIdentityError {
            switch outboxError {
            case .missingReceiverIdentity:
                return "Reconnect before sending queued uploads. | domain=ReceiverOutboxIdentityError | code=missing_receiver_identity"
            case .unknownReceiverIdentity:
                return "Queued uploads cannot be verified for this server. Reset private sync state before reconnecting. | domain=ReceiverOutboxIdentityError | code=unknown_receiver_identity"
            case .oldestItemBelongsToDifferentReceiver:
                return "Queued uploads belong to a different server. Reset private sync state before reconnecting. | domain=ReceiverOutboxIdentityError | code=different_receiver_identity"
            case .receiverTransitionRequiresEmptyOutbox:
                if let message = acceptedFinalizationRecoveryMessage {
                    return "\(message) Review Recovery in Settings. | domain=ReceiverOutboxIdentityError | code=transition_requires_empty_outbox"
                }
                return "Send queued uploads or reset private sync state before disconnecting or changing the server. | domain=ReceiverOutboxIdentityError | code=transition_requires_empty_outbox"
            }
        }
        if let authorizationError = error as? HealthKitAuthorizationError {
            switch authorizationError {
            case .healthDataUnavailable:
                return "Apple Health data is not available on this device. | domain=HealthKitAuthorizationError | code=health_data_unavailable"
            case .emptyReadTypeSet:
                return "No supported Apple Health data types are available to request on this device. | domain=HealthKitAuthorizationError | code=empty_read_type_set"
            }
        }
        if let stepError = error as? HealthKitStepCountReaderError {
            switch stepError {
            case .healthDataUnavailable:
                return "Apple Health Step Count data is not available on this device. | domain=HealthKitStepCountReaderError | code=health_data_unavailable"
            case .stepCountTypeUnavailable:
                return "Apple Health Step Count is not available on this device. | domain=HealthKitStepCountReaderError | code=step_count_type_unavailable"
            case .invalidWindow:
                return "Step Count sync range was invalid. | domain=HealthKitStepCountReaderError | code=invalid_window"
            case .anchorUnavailable:
                return "Step Count sync cursor could not be read. | domain=HealthKitStepCountReaderError | code=anchor_unavailable"
            }
        }
        if let workoutError = error as? HealthKitWorkoutReaderError {
            switch workoutError {
            case .healthDataUnavailable:
                return "Apple Health Workout data is not available on this device. | domain=HealthKitWorkoutReaderError | code=health_data_unavailable"
            case .invalidWindow:
                return "Workout sync range was invalid. | domain=HealthKitWorkoutReaderError | code=invalid_window"
            case .anchorUnavailable:
                return "Workout sync cursor could not be read. | domain=HealthKitWorkoutReaderError | code=anchor_unavailable"
            }
        }
        if let sleepError = error as? HealthKitSleepReaderError {
            switch sleepError {
            case .healthDataUnavailable:
                return "Apple Health Sleep data is not available on this device. | domain=HealthKitSleepReaderError | code=health_data_unavailable"
            case .sleepAnalysisTypeUnavailable:
                return "Apple Health Sleep Analysis is not available on this device. | domain=HealthKitSleepReaderError | code=sleep_type_unavailable"
            case .invalidWindow:
                return "Sleep sync range was invalid. | domain=HealthKitSleepReaderError | code=invalid_window"
            case .anchorUnavailable:
                return "Sleep sync cursor could not be read. | domain=HealthKitSleepReaderError | code=anchor_unavailable"
            }
        }
        if let quantityError = error as? HealthKitGenericQuantityReaderError {
            switch quantityError {
            case .healthDataUnavailable:
                return "Apple Health data is not available on this device. | domain=HealthKitGenericQuantityReaderError | code=health_data_unavailable"
            case .invalidWindow:
                return "Health data sync range was invalid. | domain=HealthKitGenericQuantityReaderError | code=invalid_window"
            case .emptyReadableTypeSet:
                return "No supported Apple Health data types are available for this sync. | domain=HealthKitGenericQuantityReaderError | code=empty_read_type_set"
            case .anchorUnavailable:
                return "Apple Health did not return an anchored quantity cursor. | domain=HealthKitGenericQuantityReaderError | code=anchor_unavailable"
            case .unsupportedCumulativeStatistics(let identifier):
                return "Apple Health does not support daily totals for \(identifier). Raw quantity sync remains supported. | domain=HealthKitGenericQuantityReaderError | code=unsupported_cumulative_statistics"
            }
        }
        let nsError = error as NSError
        var details = [error.localizedDescription]
        details.append("domain=\(nsError.domain)")
        details.append("code=\(nsError.code)")
        if let failureReason = nsError.localizedFailureReason, !failureReason.isEmpty {
            details.append("reason=\(failureReason)")
        }
        if let recoverySuggestion = nsError.localizedRecoverySuggestion, !recoverySuggestion.isEmpty {
            details.append("suggestion=\(recoverySuggestion)")
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
            details.append("underlying=\(underlying.domain)/\(underlying.code): \(underlying.localizedDescription)")
        }
        return details.joined(separator: " | ")
    }

    private func describePairingFailure(_ error: Error) -> String {
        if error is CancellationError {
            return describe(ReceiverPairingCommitBarrierError.cancelled)
        }
        if let redeemError = error as? ReceiverPairingRedeemError {
            return "\(redeemError.localizedDescription) | domain=ReceiverPairingRedeem | code=\(redeemError.diagnosticCode)"
        }
        return describe(error)
    }

    private func publishPairingFailure(_ message: String) {
        statusIsError = true
        statusMessage = message
        guard hasPendingPairing else { return }
        pairingFailurePresentation = CompanionPairingFailurePresentationState(
            rawFailure: message
        )
    }

    private func publishPairingFailure(_ prefix: String, error: Error) {
        publishPairingFailure("\(prefix): \(describePairingFailure(error))")
        pairingInputError = error as? ReceiverPairingBundleError
    }
}
