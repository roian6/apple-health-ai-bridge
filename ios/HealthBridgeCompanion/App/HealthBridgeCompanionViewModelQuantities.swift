import Foundation
#if canImport(HealthKit)
import HealthKit
#endif
#if os(iOS)
import UIKit
#endif
import SwiftUI

extension HealthBridgeCompanionViewModel {
    func syncSupportedQuantityMetrics() async {
        await syncQuantityMetrics(
            typeCodes: supportedForegroundQuantityTypeCodes,
            mode: .foreground
        )
    }

    internal func usesDailyActivityProjection(_ typeCode: String) -> Bool {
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

    internal var enabledBroadQuantityTypeCodes: [String] {
        HealthBridgeBackgroundSync.supportedAutomaticQuantityTypeCodes
    }

    internal var enabledHealthPermissionTypeCodes: [String] {
        HealthBridgeBackgroundSync.supportedUnifiedReadTypeCodes
    }

    internal func syncBackgroundAutomaticQuantityMetrics(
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

    internal enum QuantityCollectionAdmission {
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
                       let pending = pendingGenerationRetirements[typeCode],
                       let earned = try outbox.takeDailyQuantityTurn(
                           type: typeCode, binding: receiverBindingID, connection: target.generation, pending: pending
                       ) {
                        collectingGenerations[typeCode] = earned
                        let daily = await performDailyActivityAggregates(
                            typeCodes: [typeCode], executionMode: .automatic,
                            pendingGenerationRetirements: [typeCode: earned]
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
    internal struct PayloadDeliveryTarget: Equatable {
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

    internal func capturePayloadDeliveryTarget() throws -> PayloadDeliveryTarget {
        try Task.checkCancellation()
        return try currentPayloadDeliveryTarget()
    }

    // A durable Mailbox commit can predate task cancellation. Recheck its
    // authority independently of whether the task may start more work.
    internal func currentPayloadDeliveryTarget() throws -> PayloadDeliveryTarget {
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

    internal func requireCurrentPayloadDeliveryTarget(_ target: PayloadDeliveryTarget) throws {
        try requireCurrentConnectionGeneration(target.generation)
        guard try capturePayloadDeliveryTarget() == target else { throw CancellationError() }
    }

    internal func requireCurrentAcceptedDirectTarget(_ target: PayloadDeliveryTarget) throws {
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

    internal struct PayloadDelivery {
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

    internal struct AutomaticSyncProgressHold: Error {}

    internal func automaticMailboxHeldTypeCodes(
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

    internal func deliveryStatusMessage(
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

    internal func shouldStopManualSyncForPendingMailboxAcknowledgment() async -> Bool {
        guard pendingOutboxCount > 0, settingsStore.activeTransport == .mailbox,
              let outbox, let binding = settingsStore.receiverBindingID else { return false }
        do {
            try await preparePendingNutrition(outbox)
            return try !outbox.nutritionCompatibleItems(for: binding, support: .unknown).isEmpty
        } catch {
            return true
        }
    }

    internal func uploadPayloadsWithOutbox(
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
        let enqueuedItemIDs = Set(try outbox.pendingItems().map(\.id))
            .subtracting(initialItemIDs)
        refreshPendingOutboxCount()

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

    internal func sealStagedQuantities(into outbox: FileOutbox, target: PayloadDeliveryTarget) throws {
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
        refreshPendingOutboxCount()
    }

    internal func utcCalendar() -> Calendar {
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

}
