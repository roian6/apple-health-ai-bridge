import Foundation
#if canImport(HealthKit)
import HealthKit
#endif
#if os(iOS)
import UIKit
#endif
import SwiftUI

extension HealthBridgeCompanionViewModel {
    private enum ManualSyncLane: CaseIterable {
        case steps
        case dailyActivity
        case workouts
        case sleep
        case supportedQuantities
    }

    @MainActor
    internal final class ManualSyncProcessor {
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

    internal func runWithExclusiveDirectOutboxTransfer<Result>(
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
    internal func retainCurrentUploads(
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

    internal func flushAutomaticPendingOutbox(reschedulePendingUploads: Bool = true) async throws -> Bool {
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

    internal func collectAutomaticDirectTypes(
        _ processPendingTypes: @escaping AutomaticSyncEngine.ProcessPendingTypes,
        reentryTypes: Set<String>?
    ) async throws -> (
        processing: Result<Bool, Error>,
        deferredTypes: Set<String>,
        enqueuedPayloads: Bool,
        handedOff: Bool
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
            defer {
                self.directPacker = nil
                self.collectingGenerations = [:]
                self.automaticDirectPendingTypes = nil
                self.automaticDirectReentryTypes = nil
                self.automaticDirectDeferredTypes = []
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
                if (handedOff || self.requiresHandoff), self.hasCapabilityBudget, reentryTypes == nil {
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
                handedOff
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

    internal func deferAutomaticDirectTypes(_ generations: [String: Int]) -> AutomaticSyncTypeResult {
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

    internal func requireUnchangedConnectionGenerationDuringRecovery(
        _ expectedGeneration: String
    ) throws {
        try Task.checkCancellation()
        guard settingsStore.receiverSettingsGenerationToken == expectedGeneration else {
            throw CancellationError()
        }
    }

    internal func requireCommittedConnectionGenerationWhileHoldingRequestGate(
        _ expectedGeneration: String
    ) throws {
        guard settingsStore.receiverSettingsGenerationToken == expectedGeneration else {
            throw CancellationError()
        }
    }

    internal func requireCurrentConnectionGeneration(_ expectedGeneration: String) throws {
        try Task.checkCancellation()
        guard connectionTerminalBarrier.allowsPostResponseMutation(
            capturedGeneration: expectedGeneration,
            currentGeneration: settingsStore.receiverSettingsGenerationToken
        ) else {
            throw CancellationError()
        }
    }

    internal func captureReceiverSyncProgressScope() throws -> (FileSyncCursorStore, ReceiverSyncProgressScope) {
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

    internal func requireCurrentReceiverSyncProgressScope(
        _ scope: ReceiverSyncProgressScope,
        deliveryGeneration: String? = nil
    ) throws {
        try requireCurrentConnectionGeneration(scope.connectionGeneration)
        guard settingsStore.receiverBindingID == scope.receiverBindingID,
              deliveryGeneration == nil || deliveryGeneration == scope.connectionGeneration else {
            throw CancellationError()
        }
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

    internal func uploadPendingOutbox(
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

}
