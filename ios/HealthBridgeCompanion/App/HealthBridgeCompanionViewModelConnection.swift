import Foundation
#if canImport(HealthKit)
import HealthKit
#endif
#if os(iOS)
import UIKit
#endif
import SwiftUI

extension HealthBridgeCompanionViewModel {
    internal enum ConnectionIssue {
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

    internal enum ConnectionProbeResult {
        case reachable(String)
        case failed(String, issue: ConnectionIssue? = nil)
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
    private var committedMailboxBindingID: String? {
        guard let savedBearerToken = try? settingsStore.loadBearerToken() else { return nil }
        return try? Self.validatedMailboxBindingID(
            settingsStore: settingsStore,
            mailboxKeyStore: mailboxKeyStore,
            bearerToken: savedBearerToken
        )
    }

    internal var committedReceiverSettingsAreComplete: Bool {
        guard let bearerToken = try? settingsStore.loadBearerToken(),
              settingsStore.receiverBindingID != nil else {
            return false
        }
        return Self.receiverSettingsAreComplete(
            urlString: settingsStore.receiverURLString,
            bearerToken: bearerToken
        ) || committedMailboxBindingID != nil
    }

    internal var automaticSyncEnablePrerequisitesReady: Bool {
        localAutomaticSyncPrerequisitesReady
            && !hasPendingPairing
            && committedReceiverSettingsAreComplete
            && settingsStore.healthUploadBindingID != nil
    }

    internal var localAutomaticSyncPrerequisitesReady: Bool {
        bootstrapCompleted
            && healthPermissionsRequested
            && outboxIdentityMigrationReady
            && privateStorageAdmissionReady
            && !(outbox?.destructiveRecoveryIsRequested ?? false)
            && connectionTerminalBarrier.admissionIsOpen
    }

    internal var automaticSyncReady: Bool {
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

    internal var canSyncHealthData: Bool {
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
        let deadlines = backgroundSyncStore.readDeadlines(pending, now: now)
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

    internal func recordAcceptedTransfer(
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

    internal func checkReceiverHealth() async -> ConnectionProbeResult {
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

    internal var hasCapabilityBudget: Bool {
        #if os(iOS)
        let state = directApplicationState()
        return (!requiresHandoff && state.active) || state.remaining > ReceiverClient.healthCheckTimeout + 1
        #else
        return true
        #endif
    }

    internal func refreshNutritionSupport() async throws -> NutritionSupport {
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

    internal func resetPrivateSyncStateAndOutbox() throws -> FileOutboxDestructiveRecoveryResult {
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

    internal func reloadCommittedReceiverSettings() {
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

}
