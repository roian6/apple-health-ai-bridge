import CryptoKit
import Foundation
import XCTest
@testable import HealthBridgeCompanionCore

// macOS Core tests use the inert production hydrator, without provider metadata queries.
#if os(macOS)
@MainActor
final class ProductionMailboxDeliveryReplayTests: XCTestCase {
    func testAutomaticMailboxBudgetAndEnvelopeBackoff() throws {
        let fixture = try ForegroundReplayFixture()
        defer { fixture.removeTemporaryStores() }
        var time: TimeInterval = 10
        var state = ProcessInfo.ThermalState.nominal
        var policy = AutomaticMailboxPolicy()
        policy.uptime = { time }
        policy.thermalState = { state }
        XCTAssertTrue(policy.admits(attempted: 23, since: 10))
        XCTAssertFalse(policy.admits(attempted: 24, since: 10))
        XCTAssertFalse(policy.admits(attempted: 1, since: 2))
        state = .fair
        XCTAssertTrue(policy.admits(attempted: 3, since: 10))
        XCTAssertFalse(policy.admits(attempted: 4, since: 10))
        XCTAssertFalse(policy.admits(attempted: 1, since: 8))
        for hot in [ProcessInfo.ThermalState.serious, .critical] {
            state = hot
            XCTAssertFalse(policy.admits(attempted: 0, since: 10))
        }

        let candidate = fixture.root.appendingPathComponent("synthetic.hba")
        for delay in [5, 10, 20, 40, 80, 160, 300, 300] {
            policy.postpone(fixture.first, generation: "original", candidate: candidate)
            XCTAssertFalse(policy.shouldWait(fixture.second, generation: "original"))
            XCTAssertFalse(policy.shouldWait(fixture.first, generation: "replacement"))
            time += Double(delay - 1)
            XCTAssertTrue(policy.shouldWait(fixture.first, generation: "original"))
            time += 1
            XCTAssertFalse(policy.shouldWait(fixture.first, generation: "original"))
        }
        policy.postpone(fixture.first, generation: "original", candidate: candidate)
        try Data([1]).write(to: candidate)
        XCTAssertFalse(policy.shouldWait(fixture.first, generation: "original"))
        policy.reset()
        XCTAssertNil(policy.retry)
    }

    func testMailboxArtifactCacheRejectsChangedBytesAndRevalidatesOnReopen() async throws {
        for changeEnvelope in [false, true] {
            let fixture = try ForegroundReplayFixture()
            defer { fixture.removeTemporaryStores() }
            try await fixture.publishPending()
            let outbox = fixture.outbox
            var hashes = 0
            outbox.observeMailboxArtifactHash = { _ in hashes += 1 }
            let items = try outbox.pendingItems()
            let lookup = try fixture.components().ackLookup
            let head = try XCTUnwrap(items.first)
            for _ in 0..<4 {
                XCTAssertEqual(try outbox.pendingItems(), items)
                _ = try outbox.reconciledManifest()
                _ = try lookup.record(for: head)
                _ = try outbox.pendingFIFOHeadSnapshot(receiverIdentity: fixture.binding)
            }
            XCTAssertEqual(try lookup.lookup(envelopeID: Data(repeating: 0, count: 16)), .unknown)
            XCTAssertEqual(outbox.verifiedMailboxRecords.count, items.count)
            XCTAssertEqual(hashes, 0)
            XCTAssertNotNil(outbox.cleanQueue)
            let reopened = try FileOutbox(directory: outbox.directoryURL)
            XCTAssertEqual(try reopened.pendingItems(), items)
            XCTAssertEqual(reopened.verifiedMailboxArtifacts.count, items.count)
            let binding = try XCTUnwrap(head.mailboxBinding)
            let url = changeEnvelope ? outbox.directoryURL.appendingPathComponent(binding.envelopeFilename) : head.fileURL
            let date = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date)
            var bytes = try Data(contentsOf: url)
            bytes[0] ^= 1
            if changeEnvelope {
                try bytes.write(to: url, options: .atomic)
            } else {
                let file = try FileHandle(forWritingTo: url)
                try file.write(contentsOf: bytes)
                try file.close()
            }
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
            XCTAssertThrowsError(try outbox.pendingItems())
            XCTAssertThrowsError(try lookup.record(for: head))
            XCTAssertGreaterThan(hashes, 0)
            XCTAssertThrowsError(try reopened.reconciledManifest())
        }
    }

    func testCloudACKRetentionSurvivesManualRescanAfterDurableCommit() async throws {
        let fixture = try ForegroundReplayFixture()
        defer { fixture.removeTemporaryStores() }
        try await fixture.publishPending()
        let ack = try fixture.publishAck(for: fixture.first)
        let delivery = try fixture.delivery()
        delivery.retainsAcknowledgments = { _ in true }
        let first = try await delivery.deliverPending()
        XCTAssertEqual(first.finalizedItemIDs, [fixture.first.id])
        let replay = try await delivery.deliverPending()
        XCTAssertEqual(replay.finalizedCount, 0)
        XCTAssertEqual(try Data(contentsOf: ack.url), ack.bytes)
        XCTAssertEqual(try fixture.outbox.pendingItems().map(\.id), [fixture.second.id])
    }

    func testExactHeadBeforeBoundedFallback() async throws {
        for miss in [false, true] {
            let fixture = try ForegroundReplayFixture()
            defer { fixture.removeTemporaryStores() }
            var candidates: [String] = []
            fixture.prepareCandidate = { url in
                candidates.append(url.lastPathComponent)
                if miss && candidates.count == 1 { return false }
                return MailboxAckScanner.prepareCandidateForBoundedRead(url)
            }
            let delivery = try fixture.delivery()
            let publication = try await delivery.publishPendingFIFOHead()
            XCTAssertEqual(publication.attemptedCount, 1)
            XCTAssertEqual(publication.inspectedAcknowledgmentEntryCount, 0)
            XCTAssertTrue(candidates.isEmpty)
            let ack = try fixture.publishAck(for: fixture.first)
            let report = try await delivery.reconcilePendingFIFOHeadAcknowledgment(
                afterAcknowledgmentCheckpoint: nil, maximumAcknowledgmentFiles: 2
            )
            XCTAssertEqual(candidates, Array(repeating: ack.url.lastPathComponent, count: miss ? 3 : 1))
            XCTAssertEqual(report.inspectedAcknowledgmentEntryCount, miss ? 1 : 0)
            XCTAssertEqual(report.finalizedItemIDs, [fixture.first.id])
            XCTAssertEqual(report.scannedFinalCount, 1)
            XCTAssertEqual(report.scannedByteCount, Int64(ack.bytes.count))
            XCTAssertEqual(report.ackCleanupFailureCount, 0)
            // A fallback reopens the selected file for cleanup. Exact background hits leave cleanup to foreground.
            XCTAssertEqual(FileManager.default.fileExists(atPath: ack.url.path), !miss)
            XCTAssertEqual(try fixture.outbox.pendingItems().map(\.id), [fixture.second.id])
        }
    }

    func testCommitCallbackAtAtomicReplacement() async throws {
        let fixture = try ForegroundReplayFixture()
        defer { fixture.removeTemporaryStores() }
        try await fixture.publishPending()
        let outbox = fixture.outbox
        let id = fixture.first.id
        let owner = try XCTUnwrap(outbox.deliveryState(for: id)?.ownership)
        var reports: [OutboxDeliveryOwnershipV1] = []
        func reconcile() async throws {
            _ = try await fixture.delivery().reconcilePendingFIFOHeadAcknowledgment(
                afterAcknowledgmentCheckpoint: nil,
                onNewFinalization: { ownership in
                    XCTAssertEqual(try? outbox.mailboxBoundItemsForAckScanning()
                        .first(where: { $0.id == id })?.deliveryState?.phase, .committedFinalized)
                    reports.append(ownership)
                }
            )
        }
        try await reconcile()
        XCTAssertTrue(reports.isEmpty)
        _ = try fixture.publishAck(for: fixture.first)
        fixture.ackScanFault = { boundary in
            if boundary == .beforeCandidateOpen { throw CancellationError() }
        }
        do {
            try await reconcile()
            XCTFail("Expected cancellation before commit")
        } catch let error as ProductionMailboxItemDeliveryError {
            XCTAssertEqual(error.phase, .scanAck)
        }
        XCTAssertTrue(reports.isEmpty)
        fixture.ackScanFault = { _ in }
        try await reconcile()
        XCTAssertEqual(reports, [owner])
        try fixture.reopenOutbox()
        XCTAssertEqual(try fixture.outbox.deliveryState(for: id)?.ownership, owner)
        XCTAssertEqual(try fixture.outbox.deliveryState(for: id)?.phase, .committedFinalized)
        try await reconcile()
        XCTAssertEqual(reports, [owner])
    }

    func testStandalonePayloadPublicationFailureKeepsMailboxFIFORecoverable() async throws {
        let files = PayloadPublicationFault()
        let fixture = try ForegroundReplayFixture(fileManager: files)
        defer { fixture.removeTemporaryStores() }
        try await fixture.publishPending()
        _ = try fixture.publishAck(for: fixture.first)
        _ = try fixture.publishAck(for: fixture.second)
        _ = try await fixture.delivery().deliverPending()
        files.collisionTiming = .duringMove
        XCTAssertThrowsError(try fixture.outbox.enqueue(fixture.payload, receiverIdentity: fixture.binding))
        let interruptedID = try XCTUnwrap(files.interruptedID)
        XCTAssertNil(try fixture.outbox.pendingFIFOHeadSnapshot(receiverIdentity: fixture.binding))

        try fixture.reopenOutbox()
        let restored = try XCTUnwrap(fixture.outbox.pendingFIFOHeadSnapshot(receiverIdentity: fixture.binding))
        XCTAssertEqual(restored.item.id, interruptedID)
        XCTAssertEqual(restored.sequence, try XCTUnwrap(UInt64(interruptedID.prefix(20))))
        XCTAssertEqual(restored.item.receiverIdentity, fixture.binding)
        XCTAssertEqual(try Data(contentsOf: restored.item.fileURL), fixture.payload)
        let conflicts = try preservedCollisionURLs(fixture, itemID: interruptedID)
        XCTAssertEqual(conflicts.count, 1)
        XCTAssertEqual(try XCTUnwrap(conflicts.first).resourceValues(forKeys: [.isDirectoryKey]).isDirectory, true)
        let later = try fixture.outbox.enqueue(fixture.payload, receiverIdentity: fixture.binding)
        XCTAssertLessThan(restored.sequence, try XCTUnwrap(UInt64(later.id.prefix(20))))
        try fixture.reopenOutbox()
        XCTAssertEqual(try fixture.outbox.pendingItems().map(\.id), [interruptedID, later.id])

        try FileManager.default.removeItem(at: restored.item.fileURL)
        XCTAssertThrowsError(try fixture.outbox.pendingFIFOHeadSnapshot(receiverIdentity: fixture.binding)) {
            XCTAssertEqual($0 as? FileOutboxMailboxError, .finalizationConflict)
        }
        XCTAssertThrowsError(try fixture.reopenOutbox()) {
            XCTAssertEqual($0 as? FileOutboxMailboxError, .finalizationConflict)
        }
    }

    func testStandalonePreexistingDestinationCollisionPreservesStagedPayload() async throws {
        let files = PayloadPublicationFault()
        let fixture = try ForegroundReplayFixture(fileManager: files)
        defer { fixture.removeTemporaryStores() }
        try await fixture.publishPending()
        _ = try fixture.publishAck(for: fixture.first)
        _ = try fixture.publishAck(for: fixture.second)
        _ = try await fixture.delivery().deliverPending()

        files.collisionTiming = .beforeFinalCheck
        let item = try fixture.outbox.enqueue(fixture.payload, receiverIdentity: fixture.binding)
        XCTAssertEqual(item.id, files.interruptedID)
        XCTAssertEqual(try Data(contentsOf: item.fileURL), fixture.payload)
        XCTAssertEqual(try fixture.outbox.pendingFIFOHeadSnapshot(receiverIdentity: fixture.binding)?.item.id, item.id)
        try fixture.reopenOutbox()
        XCTAssertEqual(try Data(contentsOf: item.fileURL), fixture.payload)
        XCTAssertEqual(try fixture.outbox.pendingItems().map(\.id), [item.id])
        XCTAssertEqual(try preservedCollisionURLs(fixture, itemID: item.id).count, 1)
    }

    private func preservedCollisionURLs(
        _ fixture: ForegroundReplayFixture,
        itemID: String
    ) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(
            at: fixture.root.appendingPathComponent("outbox"),
            includingPropertiesForKeys: [.isDirectoryKey]
        ).filter { $0.lastPathComponent.hasPrefix(".recovery-conflict-\(itemID)-") }
    }

    func testOlderDailyProjectionACKConsumesTurnWithoutRewindingCursor() async throws {
        let fixture = try ForegroundReplayFixture()
        defer { fixture.removeTemporaryStores() }
        let turn = try await fixture.acceptDailyRaw()
        let projection = try publishDailyProjectionACK(fixture, turn: turn)
        let checkpoint = try XCTUnwrap(fixture.outbox.pendingCursorCheckpoint())
        let end = try XCTUnwrap(HealthBridgeUTCFormatter.date(from: checkpoint.cursorValue))
        let newer = HealthBridgeUTCFormatter.string(from: end.addingTimeInterval(86_400))
        try fixture.cursors.saveCursorValue(newer, receiverBindingID: fixture.binding,
                                            sourceKey: checkpoint.sourceKey, cursorKind: checkpoint.cursorKind)

        _ = try await fixture.delivery().deliverPending()
        XCTAssertEqual(try fixture.cursors.cursorValue(receiverBindingID: fixture.binding,
                                                      sourceKey: checkpoint.sourceKey, cursorKind: checkpoint.cursorKind), newer)
        XCTAssertTrue(try fixture.pendingGenerations.loadPendingObserverTypeCodeGenerations().isEmpty)
        XCTAssertNil(try fixture.outbox.mailboxDailyProjectionTurn(typeCode: turn.typeCode, receiverIdentity: fixture.binding,
                                                                  connectionGeneration: turn.connectionGeneration))
        XCTAssertEqual(try fixture.outbox.deliveryState(for: projection.id)?.phase, .committedFinalized)
        XCTAssertFalse(FileManager.default.fileExists(atPath: projection.fileURL.path))
        XCTAssertNil(try fixture.outbox.pendingFIFOHeadSnapshot(receiverIdentity: fixture.binding))
    }

    func testOnlyParseableDailyCheckpointsUseTimestampOrdering() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let outbox = try FileOutbox(directory: root)
        let cursors = CountingSyncCursorStore()
        let finalizer = OutboxDeliveryCursorFinalizer(outbox: outbox, cursorStore: cursors)
        let daily = DailyActivityAggregateSyncPolicy.cursorKind
        let earlier = "2025-01-01T00:00:00Z", later = "2025-01-02T00:00:00Z"
        for (kind, stored, target) in [(daily, earlier, later), (daily, "legacy", earlier),
                                       (daily, later, "legacy"), ("opaque-anchor", later, earlier)] {
            let checkpoint = FileOutboxCursorCheckpoint(receiverIdentity: "receiver", sourceKey: "source",
                                                        cursorKind: kind, cursorValue: target)
            try cursors.saveCursorValue(stored, receiverBindingID: "receiver", sourceKey: "source", cursorKind: kind)
            let item = try XCTUnwrap(outbox.enqueueSequence([Data("synthetic".utf8)], receiverIdentity: "receiver",
                                                           cursorCheckpoint: checkpoint).first)
            XCTAssertTrue(try finalizer.recordDirectReceiverAcceptance(itemID: item.id, receiverBindingID: "receiver"))
            XCTAssertEqual(try cursors.cursorValue(receiverBindingID: "receiver", sourceKey: "source", cursorKind: kind), target)
        }
    }

    func testRawProjectionWorkRequiresTheCanonicalAppleHealthCheckpoint() throws {
        let fixture = try ForegroundReplayFixture()
        defer { fixture.removeTemporaryStores() }
        let journal = fixture.outbox.directoryURL.appendingPathComponent(".enqueue-transaction")
        let original = try Data(contentsOf: journal)
        let type = "basal_energy"
        let source = HealthBridgeAppleHealthSource.phone.sourceKey
        func enqueue(_ lane: String, _ kind: String, _ sourceKey: String, batchType: String? = nil) throws {
            let date = Date(timeIntervalSince1970: 172_800)
            let batch = try XCTUnwrap(GenericQuantitySyncBatchFactory.makeAnchoredQuantityBatches(
                changes: HealthKitAnchoredQuantityChanges(
                    typeCode: batchType ?? lane, samples: [], deletedSamples: [], anchorCursorValue: "synthetic-anchor",
                    windowStart: date, windowEnd: date.addingTimeInterval(60)
                ), generatedAt: date.addingTimeInterval(60), cursorKind: kind
            ).first)
            _ = try fixture.outbox.enqueueSequence(
                [HealthBridgeBatchEncoder().encode(batch)], receiverIdentity: fixture.binding,
                cursorCheckpoint: FileOutboxCursorCheckpoint(
                    receiverIdentity: fixture.binding, sourceKey: sourceKey, cursorKind: kind, cursorValue: "synthetic-anchor"
                ),
                mailboxDailyProjectionWork: .raw(typeCode: lane, observerGeneration: 1,
                                                connectionGeneration: fixture.settings.receiverSettingsGenerationToken)
            )
        }
        for kind in [GenericQuantitySyncBatchFactory.anchoredCursorKind(for: "distance_walking_running"),
                     GenericQuantitySyncBatchFactory.automaticAnchoredCursorKind(for: "distance_walking_running"),
                     WorkoutSyncBatchFactory.anchoredCursorKind, DailyActivityAggregateSyncPolicy.cursorKind] {
            XCTAssertThrowsError(try enqueue(type, kind, source))
        }
        XCTAssertThrowsError(try enqueue(type, GenericQuantitySyncBatchFactory.anchoredCursorKind(for: type), "other-source"))
        XCTAssertThrowsError(try enqueue(type, GenericQuantitySyncBatchFactory.anchoredCursorKind(for: type), source,
                                         batchType: "distance_walking_running"))
        XCTAssertEqual(try Data(contentsOf: journal), original)
        XCTAssertNoThrow(try enqueue(type, GenericQuantitySyncBatchFactory.anchoredCursorKind(for: type), source))
        XCTAssertNoThrow(try enqueue(type, GenericQuantitySyncBatchFactory.automaticAnchoredCursorKind(for: type), source))
        XCTAssertNoThrow(try enqueue("active_energy", GenericQuantitySyncBatchFactory.anchoredCursorKind(for: "energy"), source))
    }

    func testRawReceiptCannotAdvanceACoherentlySubstitutedQuantityLane() async throws {
        let files = ProjectionJournalUnlinkFault()
        let fixture = try ForegroundReplayFixture(fileManager: files)
        defer { fixture.removeTemporaryStores() }
        let raw = try await fixture.stageDailyRaw()
        let coordinator = try verifiedCoordinator(fixture, item: raw)
        let root = fixture.outbox.directoryURL
        let journal = root.appendingPathComponent(".enqueue-transaction")
        let sequence = root.appendingPathComponent(".fifo-sequence")
        let original = try Data(contentsOf: journal)
        let lane = "basal_energy", other = "distance_walking_running"
        let source = HealthBridgeAppleHealthSource.phone.sourceKey
        let otherKind = GenericQuantitySyncBatchFactory.anchoredCursorKind(for: other)
        let captured = try fixture.pendingGenerations.loadPendingObserverTypeCodeGenerations()
        XCTAssertEqual(captured, [lane: 1])
        let substituted = Data(String(decoding: original, as: UTF8.self)
            .replacingOccurrences(of: lane, with: other).utf8)
        func assertHeld() async throws {
            try substituted.write(to: journal, options: .atomic)
            do {
                _ = try await coordinator.finalizeCommitted(itemID: raw.id)
                XCTFail("The accepted raw payload cannot finalize a different lane")
            } catch {}
            XCTAssertNil(try fixture.cursors.cursorValue(receiverBindingID: fixture.binding, sourceKey: source, cursorKind: otherKind))
            XCTAssertEqual(try fixture.pendingGenerations.loadPendingObserverTypeCodeGenerations(), captured)
            XCTAssertEqual(try Data(contentsOf: journal), substituted)
        }
        try await assertHeld()
        try original.write(to: journal, options: .atomic)
        XCTAssertNil(try fixture.outbox.mailboxDailyProjectionTurn(
            typeCode: other, receiverIdentity: fixture.binding, connectionGeneration: fixture.settings.receiverSettingsGenerationToken
        ))
        files.failUnlink = true
        do {
            _ = try await coordinator.finalizeCommitted(itemID: raw.id)
            XCTFail("Expected interrupted raw journal cleanup")
        } catch {
            XCTAssertTrue(files.attemptedUnlink)
        }
        files.failUnlink = false
        let saved = try Data(contentsOf: sequence)
        var manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: saved) as? [String: Any])
        var entries = try XCTUnwrap(manifest["entries"] as? [[String: Any]])
        let index = try XCTUnwrap(entries.firstIndex { $0["id"] as? String == raw.id })
        var grant = try XCTUnwrap(entries[index]["dailyProjectionGrant"] as? [String: Any])
        grant["typeCode"] = other
        grant["sourceKey"] = source
        grant["cursorKind"] = otherKind
        entries[index]["dailyProjectionGrant"] = grant
        manifest["entries"] = entries
        var turns = try XCTUnwrap(manifest["mailboxDailyProjectionTurns"] as? [[String: Any]])
        turns[0]["typeCode"] = other
        manifest["mailboxDailyProjectionTurns"] = turns
        try JSONSerialization.data(withJSONObject: manifest).write(to: sequence, options: .atomic)
        try await assertHeld()
        XCTAssertThrowsError(try FileOutbox(directory: root))
        try original.write(to: journal, options: .atomic)
        try saved.write(to: sequence, options: .atomic)
        _ = try await coordinator.finalizeCommitted(itemID: raw.id)
        XCTAssertEqual(try fixture.cursors.cursorValue(
            receiverBindingID: fixture.binding, sourceKey: source, cursorKind: GenericQuantitySyncBatchFactory.anchoredCursorKind(for: lane)
        ), "synthetic-raw")
        XCTAssertEqual(try fixture.outbox.mailboxDailyProjectionTurn(
            typeCode: lane, receiverIdentity: fixture.binding, connectionGeneration: fixture.settings.receiverSettingsGenerationToken
        )?.rawItemID, raw.id)
    }

    func testLegacyAcceptedRawCanCompleteItsCheckpointWithoutGrantingProjection() async throws {
        let fixture = try ForegroundReplayFixture()
        defer { fixture.removeTemporaryStores() }
        let raw = try await fixture.stageDailyRaw()
        let coordinator = try verifiedCoordinator(fixture, item: raw)
        let root = fixture.outbox.directoryURL
        let manifest = root.appendingPathComponent(".fifo-sequence")
        let journal = root.appendingPathComponent(".enqueue-transaction")
        func legacyEntries(_ document: [String: Any]) throws -> [String: Any] {
            var entries = try XCTUnwrap(document["entries"] as? [[String: Any]])
            let index = try XCTUnwrap(entries.firstIndex { $0["id"] as? String == raw.id })
            entries[index].removeValue(forKey: "rawCheckpointBinding")
            return document.merging(["entries": entries]) { _, new in new }
        }
        let original = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: manifest)) as? [String: Any])
        try JSONSerialization.data(withJSONObject: legacyEntries(original)).write(to: manifest, options: .atomic)
        var document = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: journal)) as? [String: Any])
        document["transactions"] = try XCTUnwrap(document["transactions"] as? [[String: Any]]).map(legacyEntries)
        try JSONSerialization.data(withJSONObject: document).write(to: journal, options: .atomic)
        XCTAssertNoThrow(try FileOutbox(directory: root))
        _ = try await coordinator.finalizeCommitted(itemID: raw.id)
        XCTAssertEqual(try fixture.outbox.deliveryState(for: raw.id)?.phase, .committedFinalized)
        XCTAssertEqual(try fixture.cursors.cursorValue(
            receiverBindingID: fixture.binding, sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey,
            cursorKind: GenericQuantitySyncBatchFactory.anchoredCursorKind(for: "basal_energy")
        ), "synthetic-raw")
        XCTAssertNil(try fixture.outbox.mailboxDailyProjectionTurn(
            typeCode: "basal_energy", receiverIdentity: fixture.binding, connectionGeneration: fixture.settings.receiverSettingsGenerationToken
        ))
        XCTAssertEqual(try fixture.pendingGenerations.loadPendingObserverTypeCodeGenerations(), ["basal_energy": 1])
    }

    private func verifiedCoordinator(_ fixture: ForegroundReplayFixture, item: FileOutboxItem) throws -> OutboxDeliveryCoordinator {
        let components = try fixture.components()
        let envelope = try components.transport.finalizedEnvelopeID(itemID: item.id)
        let event = try XCTUnwrap(components.scanner.scan().events.first { $0.handle.envelopeID == envelope })
        let coordinator = OutboxDeliveryCoordinator(
            outbox: fixture.outbox, transport: components.transport, scanner: components.scanner,
            ownership: OutboxDeliveryOwnershipV1(receiverGeneration: fixture.settings.receiverSettingsGenerationToken, resetEpoch: nil,
                                                 ackContext: components.ackContext),
            finalizer: OutboxDeliveryCursorFinalizer(outbox: fixture.outbox, cursorStore: fixture.cursors,
                                                     pendingGenerationStore: fixture.pendingGenerations)
        )
        XCTAssertEqual(try coordinator.consume(event, itemID: item.id), .ackVerified)
        return coordinator
    }

    func testVerifiedProjectionCannotRetireWorkUsingSubstitutedRawItem() async throws {
        let fixture = try ForegroundReplayFixture()
        defer { fixture.removeTemporaryStores() }
        let turn = try await fixture.acceptDailyRaw()
        let captured = [turn.typeCode: turn.observerGeneration]
        let projection = try publishDailyProjectionACK(fixture, turn: turn)
        let coordinator = try verifiedCoordinator(fixture, item: projection)
        let journal = fixture.outbox.directoryURL.appendingPathComponent(".enqueue-transaction")
        let original = try Data(contentsOf: journal)
        var document = try XCTUnwrap(JSONSerialization.jsonObject(with: original) as? [String: Any])
        var transactions = try XCTUnwrap(document["transactions"] as? [[String: Any]])
        XCTAssertEqual(transactions.count, 1)
        var stale = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(turn)) as? [String: Any])
        stale["rawItemID"] = fixture.first.id
        transactions[0]["mailboxDailyProjectionWork"] = ["projection": ["_0": stale]]
        for replaceJournalIntent in [false, true] {
            if replaceJournalIntent {
                var entries = try XCTUnwrap(transactions[0]["entries"] as? [[String: Any]])
                var intent = try XCTUnwrap(entries.first?["dailyProjectionIntent"] as? [String: Any])
                intent["turn"] = stale
                entries[0]["dailyProjectionIntent"] = intent
                transactions[0]["entries"] = entries
            }
            document["transactions"] = transactions
            let substituted = try JSONSerialization.data(withJSONObject: document)
            try substituted.write(to: journal, options: .atomic)
            do {
                _ = try await coordinator.finalizeCommitted(itemID: projection.id)
                XCTFail("An exact payload ACK cannot retire a different raw turn")
            } catch {}
            XCTAssertEqual(try Data(contentsOf: journal), substituted)
            XCTAssertEqual(try fixture.pendingGenerations.loadPendingObserverTypeCodeGenerations(), captured)
        }
        try original.write(to: journal, options: .atomic)
        _ = try await coordinator.finalizeCommitted(itemID: projection.id)
        XCTAssertTrue(try fixture.pendingGenerations.loadPendingObserverTypeCodeGenerations().isEmpty)
    }

    func testProjectionACKReplayAfterJournalUnlinkFailurePreservesNewObserverSignal() async throws {
        for fileBacked in [true, false] {
            try await assertObserverSignalSurvivesProjectionReplay(fileBacked: fileBacked)
        }
    }

    private func dailyBatch(for type: String, empty: Bool = false) throws -> HealthBridgeBatchV1 {
        let start = Date(timeIntervalSince1970: 172_800)
        let end = start.addingTimeInterval(86_400)
        return try XCTUnwrap(DailyActivityAggregateSyncBatchFactory.makeDailyActivityAggregateBatch(
            aggregates: empty ? [] : [HealthKitDailyActivityAggregate(typeCode: type, dayStart: start, dayEnd: end,
                                                                      value: 1, timeZoneIdentifier: "UTC")],
            typeCodes: [type], windowStart: start, windowEnd: end, generatedAt: end
        ))
    }

    func testProjectionEnqueueRejectsEmptyBatchWithoutLaneObservation() async throws {
        let fixture = try ForegroundReplayFixture()
        defer { fixture.removeTemporaryStores() }
        let turn = try await fixture.acceptDailyRaw()
        let batch = try dailyBatch(for: turn.typeCode, empty: true)
        XCTAssertThrowsError(try fixture.outbox.enqueueSequence(
            [HealthBridgeBatchEncoder().encode(batch)],
            receiverIdentity: fixture.binding,
            mailboxDailyProjectionWork: .projection(turn)
        ))
        XCTAssertTrue(try fixture.outbox.pendingItems().isEmpty)
    }

    func testProjectionEnqueueRejectsStatisticsObservationWithRawIntervals() async throws {
        let fixture = try ForegroundReplayFixture()
        defer { fixture.removeTemporaryStores() }
        let turn = try await fixture.acceptDailyRaw()
        let batch = try dailyBatch(for: turn.typeCode, empty: true)
        let start = Date(timeIntervalSince1970: 172_800)
        let observation = try DailyProjectionObservation(
            order: fixture.outbox.reserveDailyProjectionObservation(),
            typeCode: turn.typeCode,
            rawIntervals: [.init(clientRecordID: "mixed-raw", start: start, end: start.addingTimeInterval(60))],
            statisticsWindow: batch.exportWindow
        ).appending(to: batch)
        XCTAssertThrowsError(try fixture.outbox.enqueueSequence(
            [HealthBridgeBatchEncoder().encode(observation)],
            receiverIdentity: fixture.binding,
            mailboxDailyProjectionWork: .projection(turn)
        ))
        XCTAssertTrue(try fixture.outbox.pendingItems().isEmpty)
    }

    func testProjectionEnqueueRequiresDailyPayloadForTurnAndExactClaimedCursor() async throws {
        let fixture = try ForegroundReplayFixture()
        defer { fixture.removeTemporaryStores() }
        let turn = try await fixture.acceptDailyRaw()
        let batch = try dailyBatch(for: turn.typeCode)
        let cursor = try XCTUnwrap(batch.sync.cursors.first)
        let checkpoint = FileOutboxCursorCheckpoint(receiverIdentity: fixture.binding, sourceKey: cursor.sourceKey,
                                                    cursorKind: cursor.cursorKind, cursorValue: cursor.cursorValue)
        func enqueue(_ batch: HealthBridgeBatchV1, claiming checkpoint: FileOutboxCursorCheckpoint?,
                     retirements: [String: Int] = [:]) throws {
            _ = try fixture.outbox.enqueueSequence(
                [HealthBridgeBatchEncoder().encode(batch)], receiverIdentity: fixture.binding, cursorCheckpoint: checkpoint,
                pendingGenerationRetirements: retirements, mailboxDailyProjectionWork: .projection(turn)
            )
        }
        let otherLane = try dailyBatch(for: "distance_walking_running")
        XCTAssertThrowsError(try enqueue(otherLane, claiming: checkpoint))
        let mixed = HealthBridgeBatchV1(
            generatedAt: batch.generatedAt, exportWindow: batch.exportWindow, sources: batch.sources,
            healthTypes: batch.healthTypes, samples: otherLane.samples, workouts: [], sleepSessions: [], deletedRecords: [],
            sync: batch.sync
        )
        XCTAssertThrowsError(try enqueue(mixed, claiming: checkpoint))
        for altered in [
            HealthBridgeSyncCursor(sourceKey: "other-source", cursorKind: cursor.cursorKind, cursorValue: cursor.cursorValue),
            HealthBridgeSyncCursor(sourceKey: cursor.sourceKey, cursorKind: "other-kind", cursorValue: cursor.cursorValue),
            HealthBridgeSyncCursor(sourceKey: cursor.sourceKey, cursorKind: cursor.cursorKind, cursorValue: batch.exportWindow.startTime),
        ] {
            let mismatched = HealthBridgeBatchV1(
                generatedAt: batch.generatedAt, exportWindow: batch.exportWindow, sources: batch.sources,
                healthTypes: batch.healthTypes, samples: batch.samples, workouts: [], sleepSessions: [], deletedRecords: [],
                sync: HealthBridgeSyncContext(syncWindow: batch.sync.syncWindow, cursors: [altered])
            )
            XCTAssertThrowsError(try enqueue(mismatched, claiming: checkpoint))
        }
        let order = try fixture.outbox.reserveDailyProjectionObservation()
        let emptyBatch = try dailyBatch(for: turn.typeCode, empty: true)
        let otherObservation = try DailyProjectionObservation(
            order: order, typeCode: "distance_walking_running", statisticsWindow: batch.exportWindow
        ).appending(to: emptyBatch)
        XCTAssertThrowsError(try enqueue(otherObservation, claiming: nil))
        let empty = try DailyProjectionObservation(
            order: order, typeCode: turn.typeCode, statisticsWindow: batch.exportWindow
        ).appending(to: emptyBatch)
        XCTAssertThrowsError(try enqueue(empty, claiming: checkpoint))
        XCTAssertThrowsError(try enqueue(empty, claiming: nil, retirements: [turn.typeCode: turn.observerGeneration]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.outbox.directoryURL.appendingPathComponent(".enqueue-transaction").path))
        XCTAssertTrue(try fixture.outbox.pendingItems().isEmpty)
        XCTAssertNoThrow(try enqueue(empty, claiming: nil))
    }

    func testProjectionEnqueueBehindRawDependsOnWhetherRawCanReplaceTurn() async throws {
        for pendingType in ["basal_energy", "distance_walking_running"] {
            let fixture = try ForegroundReplayFixture()
            defer { fixture.removeTemporaryStores() }
            let turn = try await fixture.acceptDailyRaw()
            let raw = try fixture.enqueueDailyRaw(type: pendingType, observer: turn.observerGeneration + 1)
            let payload = try HealthBridgeBatchEncoder().encode(dailyBatch(for: turn.typeCode))
            func enqueue() throws -> FileOutboxItem {
                let items = try fixture.outbox.enqueueSequence(
                    [payload], receiverIdentity: fixture.binding, cursorCheckpoint: nil, mailboxDailyProjectionWork: .projection(turn)
                )
                guard let item = items.first else { throw CocoaError(.fileReadUnknown) }
                return item
            }
            if pendingType == turn.typeCode {
                let journal = fixture.outbox.directoryURL.appendingPathComponent(".enqueue-transaction")
                let original = try Data(contentsOf: journal)
                XCTAssertThrowsError(try enqueue())
                XCTAssertEqual(try Data(contentsOf: journal), original)
                XCTAssertEqual(try fixture.outbox.pendingItems().map(\.id), [raw.id])
            } else {
                let projection = try enqueue()
                XCTAssertEqual(try fixture.outbox.pendingItems().map(\.id), [raw.id, projection.id])
            }
        }
    }

    private func publishDailyProjectionACK(
        _ fixture: ForegroundReplayFixture, turn: MailboxDailyProjectionTurn
    ) throws -> FileOutboxItem {
        let batch = try dailyBatch(for: turn.typeCode)
        let payload = try HealthBridgeBatchEncoder().encode(batch)
        let projection = try XCTUnwrap(fixture.outbox.enqueueSequence(
            [payload], receiverIdentity: fixture.binding,
            cursorCheckpoint: FileOutboxCursorCheckpoint(
                receiverIdentity: fixture.binding, sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey,
                cursorKind: DailyActivityAggregateSyncPolicy.cursorKind, cursorValue: batch.exportWindow.endTime
            ),
            pendingGenerationRetirements: [turn.typeCode: turn.observerGeneration],
            mailboxDailyProjectionWork: .projection(turn)
        ).first)
        try fixture.stage(projection, through: .providerObserved)
        _ = try fixture.publishAck(for: projection, receipt: committedReceipt(payload: payload))
        return projection
    }

    private func assertObserverSignalSurvivesProjectionReplay(fileBacked: Bool) async throws {
        let files = ProjectionJournalUnlinkFault()
        let fixture = try ForegroundReplayFixture(fileManager: files, fileBackedObservers: fileBacked)
        defer { fixture.removeTemporaryStores() }
        let turn = try await fixture.acceptDailyRaw()
        let projection = try publishDailyProjectionACK(fixture, turn: turn)
        files.failUnlink = true
        do {
            _ = try await fixture.delivery().deliverPending()
            XCTFail("Projection finalization must encounter the injected journal unlink failure")
        } catch {
            XCTAssertTrue(files.attemptedUnlink)
        }
        XCTAssertEqual(try fixture.outbox.deliveryState(for: projection.id)?.phase, .ackVerified)
        XCTAssertTrue(try fixture.pendingGenerations.loadPendingObserverTypeCodeGenerations().isEmpty)
        if fileBacked {
            try assertConsumptionProofBindings(fixture, turn: turn, projection: projection)
        }

        let reopened = BackgroundSyncSettingsStore(
            userDefaults: fixture.defaults,
            observerDirtinessStore: fileBacked
                ? FileBackgroundObserverDirtinessStore(fileURL: fixture.root.appendingPathComponent("pending-generations.json"))
                : nil
        )
        try reopened.markPendingObserverTypeCodes([turn.typeCode])
        let later = try reopened.loadPendingObserverTypeCodeGenerations()
        XCTAssertGreaterThan(try XCTUnwrap(later[turn.typeCode]), turn.observerGeneration)
        try fixture.reopenOutbox()
        _ = try await fixture.delivery().deliverPending()
        XCTAssertEqual(try fixture.outbox.deliveryState(for: projection.id)?.phase, .committedFinalized)
        XCTAssertEqual(try reopened.loadPendingObserverTypeCodeGenerations(), later)
        try reopened.resetPendingObserverDirtiness()
        try reopened.markPendingObserverTypeCodes([turn.typeCode])
        XCTAssertEqual(try reopened.loadPendingObserverTypeCodeGenerations(), [turn.typeCode: 1])
    }

    private func assertConsumptionProofBindings(
        _ fixture: ForegroundReplayFixture, turn: MailboxDailyProjectionTurn, projection: FileOutboxItem
    ) throws {
        let root = fixture.outbox.directoryURL
        let url = root.appendingPathComponent(".fifo-sequence")
        let original = try Data(contentsOf: url)
        let manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: original) as? [String: Any])
        let entries = try XCTUnwrap(manifest["entries"] as? [[String: Any]])
        let i = try XCTUnwrap(entries.firstIndex { $0["id"] as? String == turn.rawItemID })
        let grant = try XCTUnwrap(entries[i]["dailyProjectionGrant"] as? [String: Any])
        let proof = try XCTUnwrap(grant["consumption"] as? [String: Any])
        XCTAssertEqual(proof["projectionItemID"] as? String, projection.id)
        XCTAssertNil(try FileOutbox(directory: root).mailboxDailyProjectionTurn(
            typeCode: turn.typeCode, receiverIdentity: turn.receiverIdentity, connectionGeneration: turn.connectionGeneration
        ))
        func replacing(_ path: ArraySlice<String>, in object: [String: Any], with value: Any) throws -> [String: Any] {
            let key = try XCTUnwrap(path.first)
            XCTAssertNotNil(object[key])
            var result = object
            if path.count == 1 { result[key] = value }
            else { result[key] = try replacing(path.dropFirst(), in: XCTUnwrap(object[key] as? [String: Any]), with: value) }
            return result
        }
        let wrongID = Data(repeating: 0xfe, count: 16).base64EncodedString()
        let corruptions: [([String], Any)] = [
            (["projectionItemID"], fixture.first.id),
            (["projectionReceipt", "envelopeID"], wrongID),
            (["projectionReceipt", "payloadSHA256"], String(repeating: "0", count: 64)),
            (["rawReceipt", "envelopeID"], wrongID),
            (["rawReceipt", "payloadSHA256"], String(repeating: "0", count: 64)),
            (["intent", "turn", "rawItemID"], fixture.second.id),
            (["intent", "turn", "typeCode"], "distance_walking_running"),
            (["intent", "turn", "observerGeneration"], turn.observerGeneration + 1),
            (["intent", "turn", "receiverIdentity"], "other-receiver"),
            (["intent", "turn", "connectionGeneration"], "other-generation"),
            (["intent", "retirements"], [String: Int]()),
            (["intent", "cursorCheckpoint", "cursorKind"], "other-kind"),
        ]
        for (path, value) in corruptions {
            var damaged = entries
            var witness = grant
            witness["consumption"] = try replacing(path[...], in: proof, with: value)
            damaged[i]["dailyProjectionGrant"] = witness
            let altered = manifest.merging(["entries": damaged]) { _, new in new }
            try JSONSerialization.data(withJSONObject: altered).write(to: url, options: .atomic)
            XCTAssertThrowsError(try FileOutbox(directory: root), path.joined(separator: "."))
        }
        try original.write(to: url, options: .atomic)
    }

    func testReopenedDailyTurnRequiresItsOwnCommittedRawReceipt() async throws {
        let fixture = try ForegroundReplayFixture()
        defer { fixture.removeTemporaryStores() }
        let root = fixture.outbox.directoryURL
        let url = root.appendingPathComponent(".fifo-sequence")
        XCTAssertNil(try FileOutbox(directory: root).mailboxDailyProjectionTurn(
            typeCode: "basal_energy", receiverIdentity: fixture.binding,
            connectionGeneration: fixture.settings.receiverSettingsGenerationToken
        ))
        let turn = try await fixture.acceptDailyRaw()
        let waiting = try fixture.outbox.enqueue(fixture.payload, receiverIdentity: fixture.binding)
        try fixture.stage(waiting, through: .providerObserved)
        let original = try Data(contentsOf: url)
        let manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: original) as? [String: Any])
        let claim = try XCTUnwrap((manifest["mailboxDailyProjectionTurns"] as? [[String: Any]])?.first)
        func reopen() throws -> MailboxDailyProjectionTurn? {
            try FileOutbox(directory: root).mailboxDailyProjectionTurn(
                typeCode: turn.typeCode, receiverIdentity: fixture.binding, connectionGeneration: turn.connectionGeneration
            )
        }
        XCTAssertEqual(try reopen(), turn)
        XCTAssertEqual(try fixture.outbox.deliveryState(for: turn.rawItemID)?.phase, .committedFinalized)

        var variants: [(String, [String: Any])] = []
        for (field, value): (String, Any) in [
            ("rawItemID", "00000000000000000999-00000000-0000-0000-0000-000000000999"),
            ("rawItemID", waiting.id), ("rawItemID", fixture.first.id), ("receiverIdentity", "other-receiver"),
            ("connectionGeneration", "other-generation"), ("connectionGeneration", ""),
            ("typeCode", "../invalid"), ("typeCode", "distance_walking_running"),
            ("observerGeneration", 0), ("observerGeneration", turn.observerGeneration + 1),
        ] {
            var altered = claim
            altered[field] = value
            variants.append(("\(field)=\(value)", manifest.merging(["mailboxDailyProjectionTurns": [altered]]) { _, new in new }))
        }
        variants.append(("duplicate", manifest.merging(["mailboxDailyProjectionTurns": [claim, claim]]) { _, new in new }))
        let entries = try XCTUnwrap(manifest["entries"] as? [[String: Any]])
        let index = try XCTUnwrap(entries.firstIndex { $0["id"] as? String == turn.rawItemID })
        let grant = try XCTUnwrap(entries[index]["dailyProjectionGrant"] as? [String: Any])
        for (field, value) in [("sourceKey", "other-source"),
                               ("cursorKind", GenericQuantitySyncBatchFactory.anchoredCursorKind(for: "distance_walking_running"))] {
            var altered = entries
            altered[index]["dailyProjectionGrant"] = grant.merging([field: value]) { _, new in new }
            variants.append((field, manifest.merging(["entries": altered]) { _, new in new }))
        }
        let state = try XCTUnwrap(entries[index]["deliveryState"] as? [String: Any])
        var observed = state
        observed["phase"] = OutboxDeliveryPhase.providerObserved.rawValue
        observed.removeValue(forKey: "committedReceipt")
        var badDigest = state
        var receipt = try XCTUnwrap(state["committedReceipt"] as? [String: Any])
        var otherReceipt = receipt
        otherReceipt["envelopeID"] = Data(repeating: 0xff, count: 16).base64EncodedString()
        var otherEnvelope = state
        otherEnvelope["committedReceipt"] = otherReceipt
        receipt["payloadSHA256"] = String(repeating: "0", count: 64)
        badDigest["committedReceipt"] = receipt
        for (name, alteredState) in [
            ("unacknowledged", observed), ("mismatched receipt digest", badDigest), ("substituted receipt", otherEnvelope),
        ] {
            var altered = entries
            altered[index]["deliveryState"] = alteredState
            variants.append((name, manifest.merging(["entries": altered]) { _, new in new }))
        }
        for (name, malformed) in variants {
            try JSONSerialization.data(withJSONObject: malformed).write(to: url, options: .atomic)
            XCTAssertThrowsError(try reopen(), name)
        }
        try original.write(to: url, options: .atomic)
        XCTAssertEqual(try reopen(), turn)
    }

    func testLogicalPriorityAndOrdinarySplitRecovery() async throws {
        try await checkPublishedHeadBeforeOrdinaryRecovery()
        enum Path: CaseIterable { case priority, ordinary, publicAcknowledgment }
        for path in Path.allCases {
            let fixture = try ForegroundReplayFixture()
            defer { fixture.removeTemporaryStores() }
            let outbox = fixture.outbox
            try fixture.stage(fixture.first, through: .providerObserved)
            _ = try fixture.publishAck(for: fixture.first)
            fixture.cursors.rejectWrites = true
            do {
                _ = try await fixture.delivery().reconcilePendingFIFOHeadAcknowledgment(
                    afterAcknowledgmentCheckpoint: nil
                )
                XCTFail("Expected a verified head with an interrupted cursor write")
            } catch ProductionMailboxDeliveryPhaseError.consumeAck {}
            fixture.cursors.rejectWrites = false
            let state = try XCTUnwrap(outbox.deliveryState(for: fixture.first.id))
            XCTAssertEqual(state.phase, .ackVerified)
            let owner = try XCTUnwrap(state.ownership)
            let context = OutboxDeliveryFinalizationContext(itemID: fixture.first.id, ownership: owner)

            try await outbox.prepareNutritionCompatibility()
            try outbox.prepareNutritionProjection(
                for: fixture.second, payloads: (fixture.payload, fixture.payload), cursors: []
            )
            let sibling = try XCTUnwrap(outbox.pendingItems().first {
                $0.id != fixture.first.id && $0.id != fixture.second.id
            })
            let original = try Data(contentsOf: sibling.fileURL)
            let record = try XCTUnwrap(outbox.finalizationRecordReadyForDelivery(
                itemID: fixture.first.id, ownership: owner
            ))
            // Damage the later split only after the head has passed validation.
            let damage = { try (original + Data([32])).write(to: sibling.fileURL) }
            switch path {
            case .priority:
                fixture.cursors.afterWrite = damage
                let snapshot = try XCTUnwrap(outbox.pendingFIFOHeadSnapshot(receiverIdentity: fixture.binding))
                let finalizer = OutboxDeliveryCursorFinalizer(
                    outbox: outbox, cursorStore: fixture.cursors, proofStore: fixture.proofs,
                    pendingGenerationStore: fixture.pendingGenerations, fifoHeadSnapshot: snapshot
                )
                try finalizer.finalize(context)
            case .ordinary:
                fixture.cursors.afterWrite = damage
                let finalizer = OutboxDeliveryCursorFinalizer(outbox: outbox, cursorStore: fixture.cursors)
                XCTAssertThrowsError(try finalizer.finalize(context)) { error in
                    XCTAssertEqual(error as? FileOutboxNutritionError, .invalidSplit)
                }
            case .publicAcknowledgment:
                try damage()
                XCTAssertThrowsError(try outbox.acknowledgeFinalizationRecord(record)) { error in
                    XCTAssertEqual(error as? FileOutboxNutritionError, .invalidSplit)
                }
            }
            XCTAssertEqual(fixture.cursors.writes, path == .publicAcknowledgment ? [] : [fixture.firstCheckpoint.cursorValue])
            XCTAssertThrowsError(try outbox.pendingItems())
            try original.write(to: sibling.fileURL)
            try fixture.reopenOutbox()
            XCTAssertEqual(try fixture.outbox.deliveryState(for: fixture.first.id)?.ownership, owner)
            let reopened = OutboxDeliveryCursorFinalizer(outbox: fixture.outbox, cursorStore: fixture.cursors)
            XCTAssertTrue(try reopened.isFinalized(context), "Replayed transaction after \(path)")
        }
    }

    private func checkPublishedHeadBeforeOrdinaryRecovery() async throws {
        let fixture = try ForegroundReplayFixture()
        defer { fixture.removeTemporaryStores() }
        let outbox = fixture.outbox
        try await outbox.prepareNutritionCompatibility()
        try outbox.prepareNutritionProjection(
            for: fixture.first, payloads: (fixture.payload, fixture.payload), cursors: []
        )
        let child = try XCTUnwrap(outbox.nutritionCompatibleItems(for: fixture.binding, support: .unknown).first)
        XCTAssertNotEqual(child.id, fixture.first.id)
        try fixture.stage(child, through: .published)
        let acknowledgment = try fixture.publishAck(for: child)
        try await outbox.prepareNutritionCompatibility()
        let prior = Set(try outbox.pendingItems().map(\.id))
        try outbox.prepareNutritionProjection(
            for: fixture.second, payloads: (fixture.payload, fixture.payload), cursors: []
        )
        let later = try XCTUnwrap(outbox.pendingItems().first { !prior.contains($0.id) })
        let original = try Data(contentsOf: later.fileURL)
        try (original + Data([32])).write(to: later.fileURL)
        let snapshot = try XCTUnwrap(outbox.pendingFIFOHeadSnapshot(receiverIdentity: fixture.binding))
        XCTAssertEqual(snapshot.item.id, child.id)
        var reports = 0
        do {
            _ = try await fixture.delivery().deliverPending { _ in reports += 1 }
            XCTFail("The ordinary pass must surface the damaged split")
        } catch FileOutboxNutritionError.invalidSplit {}
        XCTAssertEqual(reports, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: acknowledgment.url.path))
        let committed = try XCTUnwrap(outbox.mailboxBoundItemsForAckScanning().first { $0.id == child.id })
        XCTAssertEqual(committed.deliveryState?.phase, .committedFinalized)
        XCTAssertTrue(fixture.cursors.writes.isEmpty)
        try original.write(to: later.fileURL)
    }

    func testForegroundPriorityObservesPublishedSnapshotBeforeLaterSplitRecoveryFault() async throws {
        enum Interrupted: Error { case recovery }
        let fixture = try ForegroundReplayFixture()
        defer { fixture.removeTemporaryStores() }
        try fixture.stage(fixture.first, through: .published)
        _ = try fixture.publishAck(for: fixture.first)
        let later = try XCTUnwrap(fixture.outbox.enqueueSequence(
            [fixture.payload], receiverIdentity: fixture.binding
        ).first)
        try await fixture.outbox.prepareNutritionCompatibility()
        fixture.outbox.nutritionSplitFault = { boundary in
            if boundary == .intentPersisted { throw Interrupted.recovery }
        }
        XCTAssertThrowsError(try fixture.outbox.prepareNutritionProjection(
            for: later, payloads: (fixture.payload, fixture.payload), cursors: []
        ))
        fixture.outbox.nutritionSplitFault = { boundary in
            if boundary == .supportedPayloadInstalled { throw Interrupted.recovery }
        }
        var finalizationCount = 0

        do {
            _ = try await fixture.delivery().deliverPending { _ in finalizationCount += 1 }
            XCTFail("Ordinary recovery must surface the injected later split fault")
        } catch Interrupted.recovery {}

        XCTAssertEqual(finalizationCount, 1)
        let committed = try XCTUnwrap(
            fixture.outbox.mailboxBoundItemsForAckScanning().first { $0.id == fixture.first.id }
        )
        XCTAssertEqual(committed.deliveryState?.phase, .committedFinalized)
    }

    func testForegroundPriorityFinalizesExactHeadBeforeLaterIncompleteNutritionSplitRecovery() async throws {
        enum Interrupted: Error { case splitIntent }
        let fixture = try ForegroundReplayFixture()
        defer { fixture.removeTemporaryStores() }
        try fixture.stage(fixture.first, through: .providerObserved)
        _ = try fixture.publishAck(for: fixture.first)
        let later = try XCTUnwrap(fixture.outbox.enqueueSequence(
            [fixture.payload], receiverIdentity: fixture.binding
        ).first)
        try await fixture.outbox.prepareNutritionCompatibility()
        fixture.outbox.nutritionSplitFault = { boundary in
            if boundary == .intentPersisted { throw Interrupted.splitIntent }
        }
        XCTAssertThrowsError(try fixture.outbox.prepareNutritionProjection(
            for: later,
            payloads: (fixture.payload, fixture.payload),
            cursors: []
        )) { error in
            XCTAssertTrue(error is Interrupted)
        }
        fixture.outbox.nutritionSplitFault = { _ in }
        var finalizationCount = 0

        _ = try await fixture.delivery().deliverPending { _ in
            finalizationCount += 1
        }

        XCTAssertEqual(finalizationCount, 1)
        XCTAssertEqual(
            try fixture.outbox.deliveryState(for: fixture.first.id)?.phase,
            .committedFinalized
        )
    }

    func testForegroundPriorityAdvancesPublishedHeadBeforeExactAck() async throws {
        let fixture = try ForegroundReplayFixture()
        defer { fixture.removeTemporaryStores() }
        try fixture.stage(fixture.first, through: .published)
        _ = try fixture.publishAck(for: fixture.first)
        var lifecycle: [String] = []
        fixture.observe = { _, _ in
            lifecycle.append("observed")
            return true
        }

        _ = try await fixture.delivery().deliverPending { _ in
            lifecycle.append("head-finalized")
        }

        XCTAssertEqual(lifecycle.first, "observed")
        XCTAssertEqual(lifecycle.dropFirst().first, "head-finalized")
        XCTAssertEqual(
            try fixture.outbox.deliveryState(for: fixture.first.id)?.phase,
            .committedFinalized
        )
    }

    func testForegroundPriorityRejectsGenerationChangeBeforePublishedObservation() async throws {
        let fixture = try ForegroundReplayFixture()
        defer { fixture.removeTemporaryStores() }
        try fixture.stage(fixture.first, through: .published)
        let acknowledgment = try fixture.publishAck(for: fixture.first)
        var generationChanges = 0
        fixture.ackScanFault = { boundary in
            guard boundary == .afterCandidateOpen else { return }
            generationChanges += 1
            try fixture.settings.invalidateReceiverSettingsGeneration()
        }
        var observations = 0
        fixture.observe = { _, _ in
            observations += 1
            return true
        }

        do {
            _ = try await fixture.delivery().deliverPending()
            XCTFail("A stale receiver generation must fail before provider observation")
        } catch is CancellationError {}

        XCTAssertEqual(generationChanges, 1)
        XCTAssertEqual(observations, 0)
        XCTAssertEqual(
            try fixture.outbox.deliveryState(for: fixture.first.id)?.phase,
            .published
        )
        XCTAssertEqual(try Data(contentsOf: acknowledgment.url), acknowledgment.bytes)
        XCTAssertTrue(fixture.cursors.writes.isEmpty)
    }

    func testForegroundPriorityProviderLagWaitsAndContinuesOrdinaryDelivery() async throws {
        let fixture = try ForegroundReplayFixture()
        defer { fixture.removeTemporaryStores() }
        try fixture.stage(fixture.first, through: .published)
        let acknowledgment = try fixture.publishAck(for: fixture.first)
        var observations: [String: Int] = [:]
        fixture.observe = { url, _ in
            observations[url.lastPathComponent, default: 0] += 1
            return false
        }
        var finalizationCount = 0

        let summary = try await fixture.delivery().deliverPending { _ in
            finalizationCount += 1
        }

        XCTAssertEqual(summary.attemptedCount, 2)
        XCTAssertEqual(summary.finalizedCount, 0)
        XCTAssertEqual(summary.waitingCount, 2)
        XCTAssertEqual(finalizationCount, 0)
        XCTAssertEqual(observations.values.sorted(), [2, 5])
        XCTAssertEqual(
            try fixture.outbox.deliveryState(for: fixture.first.id)?.phase,
            .published
        )
        XCTAssertEqual(
            try fixture.outbox.deliveryState(for: fixture.second.id)?.phase,
            .published
        )
        XCTAssertNotNil(try fixture.outbox.mailboxBinding(for: fixture.second.id))
        XCTAssertEqual(try Data(contentsOf: acknowledgment.url), acknowledgment.bytes)
        XCTAssertTrue(fixture.cursors.writes.isEmpty)
    }

    func testCommittedRemainderSnapshotAllowsPhysicallyEarlierNextLogicalHead() async throws {
        let fixture = try ForegroundReplayFixture()
        defer { fixture.removeTemporaryStores() }
        try await fixture.outbox.prepareNutritionCompatibility()
        let beforeSplitIDs = Set(try fixture.outbox.pendingItems().map(\.id))
        try fixture.outbox.prepareNutritionProjection(
            for: fixture.first,
            payloads: (fixture.payload, fixture.payload),
            cursors: []
        )
        let splitChildren = try fixture.outbox.pendingItems().filter {
            !beforeSplitIDs.contains($0.id)
        }
        XCTAssertEqual(splitChildren.count, 2)
        let supported = try XCTUnwrap(
            fixture.outbox.nutritionCompatibleItems(
                for: fixture.binding,
                support: .unknown
            ).first
        )
        try fixture.stage(supported, through: .providerObserved)
        let supportedAcknowledgment = try fixture.publishAck(for: supported)
        var supportedFinalizationCount = 0
        let supportedSummary = try await fixture.delivery()
            .reconcilePendingFIFOHeadAcknowledgment(
                afterAcknowledgmentCheckpoint: nil,
                policy: .foregroundCommittedOnly,
                onNewFinalization: { _ in supportedFinalizationCount += 1 }
            )
        XCTAssertEqual(supportedSummary.finalizedCount, 1)
        XCTAssertEqual(supportedFinalizationCount, 1)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: supportedAcknowledgment.url.path)
        )
        XCTAssertTrue(fixture.cursors.writes.isEmpty)
        let remainder = try XCTUnwrap(
            fixture.outbox.nutritionCompatibleItems(
                for: fixture.binding,
                support: .supported
            ).first
        )
        XCTAssertTrue(splitChildren.contains { $0.id == remainder.id })
        try fixture.stage(remainder, through: .providerObserved)
        let acknowledgment = try fixture.publishAck(for: remainder)

        let manifestData = try Data(
            contentsOf: fixture.outbox.directoryURL.appendingPathComponent(".fifo-sequence")
        )
        let manifestObject = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: manifestData) as? [String: Any]
        )
        let manifestEntries = try XCTUnwrap(manifestObject["entries"] as? [[String: Any]])
        func sequence(for itemID: String) throws -> Int {
            let entry = try XCTUnwrap(
                manifestEntries.first { ($0["id"] as? String) == itemID }
            )
            return try XCTUnwrap(entry["sequence"] as? Int)
        }
        let parentSequence = try sequence(for: fixture.first.id)
        let ordinarySequence = try sequence(for: fixture.second.id)
        let remainderSequence = try sequence(for: remainder.id)
        XCTAssertLessThan(parentSequence, ordinarySequence)
        XCTAssertLessThan(ordinarySequence, remainderSequence)
        var finalizationCount = 0

        let summary = try await fixture.delivery().deliverPending { _ in
            finalizationCount += 1
        }

        XCTAssertEqual(finalizationCount, 1)
        XCTAssertEqual(summary.finalizedCount, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: acknowledgment.url.path))
        XCTAssertEqual(
            try fixture.outbox.deliveryState(for: remainder.id)?.phase,
            .committedFinalized
        )
        XCTAssertEqual(
            try fixture.outbox.deliveryState(for: fixture.second.id)?.phase,
            .providerObserved
        )
        XCTAssertEqual(fixture.cursors.writes, [fixture.firstCheckpoint.cursorValue])
    }

    func testForegroundPrioritySelectsLogicalNutritionChildBeforeCorruptLaterSplitRecovery() async throws {
        let fixture = try ForegroundReplayFixture(
            includesPendingGenerationRetirement: true,
            pendingGenerationRetirementTypeCode: "workouts"
        )
        defer { fixture.removeTemporaryStores() }
        try await fixture.outbox.prepareNutritionCompatibility()
        let beforeHeadSplitIDs = Set(try fixture.outbox.pendingItems().map(\.id))
        try fixture.outbox.prepareNutritionProjection(
            for: fixture.first,
            payloads: (fixture.payload, fixture.payload),
            cursors: []
        )
        let headChildren = try fixture.outbox.pendingItems().filter {
            !beforeHeadSplitIDs.contains($0.id)
        }
        XCTAssertEqual(headChildren.count, 2)
        let supported = try XCTUnwrap(
            fixture.outbox.nutritionCompatibleItems(
                for: fixture.binding,
                support: .unknown
            ).first
        )
        XCTAssertTrue(headChildren.contains { $0.id == supported.id })
        XCTAssertNotEqual(supported.id, fixture.first.id)

        let sleepURL = fixture.root.appendingPathComponent("logical-head-sleep.json")
        let sleep = try FileSleepSyncManifestStore(fileURL: sleepURL)
        let generation = fixture.settings.receiverSettingsGenerationToken
        let sleepManifest = SleepSyncBatchFactory.makeManifestReservation(
            receiverSettingsGeneration: generation,
            historyDepth: .allAvailable,
            historyStartDate: nil,
            baselineResetEpoch: 23
        )
        try sleep.savePendingTransition(.init(
            payload: fixture.payload,
            manifest: sleepManifest,
            receiverBindingID: fixture.binding,
            connectionGeneration: generation,
            outboxItemID: supported.id
        ))
        _ = try await fixture.delivery(sleepStore: sleep).publishPendingFIFOHead()
        XCTAssertEqual(
            try fixture.outbox.deliveryState(for: supported.id)?.phase,
            .providerObserved
        )

        try await fixture.outbox.prepareNutritionCompatibility()
        let beforeLaterSplitIDs = Set(try fixture.outbox.pendingItems().map(\.id))
        try fixture.outbox.prepareNutritionProjection(
            for: fixture.second,
            payloads: (fixture.payload, fixture.payload),
            cursors: []
        )
        let laterChildren = try fixture.outbox.pendingItems().filter {
            !beforeLaterSplitIDs.contains($0.id)
        }
        XCTAssertEqual(laterChildren.count, 2)
        _ = try fixture.publishAck(for: supported)
        let corruptLaterURL = try XCTUnwrap(laterChildren.first).fileURL
        let originalLaterBytes = try Data(contentsOf: corruptLaterURL)
        var corruptLaterBytes = originalLaterBytes
        corruptLaterBytes.append(0x20)
        try corruptLaterBytes.write(to: corruptLaterURL)
        defer { try? originalLaterBytes.write(to: corruptLaterURL) }
        let expectedGenerations = try fixture.pendingGenerations
            .loadPendingObserverTypeCodeGenerations()
        XCTAssertFalse(expectedGenerations.isEmpty)
        var finalizationCount = 0

        for _ in 0 ..< 2 {
            do {
                _ = try await fixture.delivery(sleepStore: sleep).deliverPending { _ in
                    finalizationCount += 1
                }
                XCTFail("Ordinary Nutrition recovery must surface the corrupt later split")
            } catch FileOutboxNutritionError.invalidSplit {}
        }

        let manifestData = try Data(
            contentsOf: fixture.outbox.directoryURL.appendingPathComponent(".fifo-sequence")
        )
        let manifestObject = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: manifestData) as? [String: Any]
        )
        let manifestEntries = try XCTUnwrap(manifestObject["entries"] as? [[String: Any]])
        let parentEntry = try XCTUnwrap(
            manifestEntries.first { ($0["id"] as? String) == fixture.first.id }
        )
        let supportedEntry = try XCTUnwrap(
            manifestEntries.first { ($0["id"] as? String) == supported.id }
        )
        XCTAssertLessThan(
            try XCTUnwrap(parentEntry["sequence"] as? Int),
            try XCTUnwrap(supportedEntry["sequence"] as? Int)
        )
        let supportedState = try XCTUnwrap(
            supportedEntry["deliveryState"] as? [String: Any]
        )
        XCTAssertEqual(
            supportedState["phase"] as? String,
            OutboxDeliveryPhase.committedFinalized.rawValue
        )
        XCTAssertEqual(finalizationCount, 1)
        XCTAssertTrue(fixture.cursors.writes.isEmpty)
        XCTAssertEqual(
            try fixture.pendingGenerations.loadPendingObserverTypeCodeGenerations(),
            expectedGenerations
        )
        XCTAssertNil(try sleep.loadPendingTransition())
        XCTAssertEqual(try sleep.loadManifest(), sleepManifest)
    }

    func testForegroundPriorityDefersLaterNutritionRecoveryUntilAfterHeadCommit() async throws {
        let fixture = try ForegroundReplayFixture(
            includesPendingGenerationRetirement: true,
            pendingGenerationRetirementTypeCode: "workouts"
        )
        defer { fixture.removeTemporaryStores() }
        let sleepURL = fixture.root.appendingPathComponent("sleep.json")
        let sleep = try FileSleepSyncManifestStore(fileURL: sleepURL)
        let generation = fixture.settings.receiverSettingsGenerationToken
        let sleepManifest = SleepSyncBatchFactory.makeManifestReservation(
            receiverSettingsGeneration: generation,
            historyDepth: .allAvailable,
            historyStartDate: nil,
            baselineResetEpoch: 17
        )
        try sleep.savePendingTransition(.init(
            payload: fixture.payload,
            manifest: sleepManifest,
            receiverBindingID: fixture.binding,
            connectionGeneration: generation,
            outboxItemID: fixture.first.id
        ))
        _ = try await fixture.delivery(sleepStore: sleep).publishPendingFIFOHead()
        let later = try XCTUnwrap(fixture.outbox.enqueueSequence(
            [fixture.payload], receiverIdentity: fixture.binding
        ).first)
        try await fixture.outbox.prepareNutritionCompatibility()
        let beforeSplitIDs = Set(try fixture.outbox.pendingItems().map(\.id))
        try fixture.outbox.prepareNutritionProjection(
            for: later,
            payloads: (fixture.payload, fixture.payload),
            cursors: []
        )
        let splitChildren = try fixture.outbox.pendingItems().filter {
            !beforeSplitIDs.contains($0.id)
        }
        XCTAssertEqual(splitChildren.count, 2)
        let splitChildURL = try XCTUnwrap(splitChildren.first).fileURL
        let originalSplitBytes = try Data(contentsOf: splitChildURL)
        _ = try fixture.publishAck(for: fixture.first)
        var corruptBytes = originalSplitBytes
        corruptBytes.append(0x20)
        try corruptBytes.write(to: splitChildURL)
        defer { try? originalSplitBytes.write(to: splitChildURL) }
        var finalizationCount = 0

        for _ in 0 ..< 2 {
            do {
                _ = try await fixture.delivery(sleepStore: sleep).deliverPending { _ in
                    finalizationCount += 1
                }
                XCTFail("Ordinary Nutrition recovery must surface the corrupt later split")
            } catch FileOutboxNutritionError.invalidSplit {}
        }

        let manifestData = try Data(
            contentsOf: fixture.outbox.directoryURL.appendingPathComponent(".fifo-sequence")
        )
        let manifestObject = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: manifestData) as? [String: Any]
        )
        let manifestEntries = try XCTUnwrap(manifestObject["entries"] as? [[String: Any]])
        let committedHead = try XCTUnwrap(
            manifestEntries.first { ($0["id"] as? String) == fixture.first.id }
        )
        let committedHeadState = try XCTUnwrap(committedHead["deliveryState"] as? [String: Any])
        XCTAssertEqual(
            committedHeadState["phase"] as? String,
            OutboxDeliveryPhase.committedFinalized.rawValue
        )
        XCTAssertEqual(finalizationCount, 1)
        XCTAssertEqual(fixture.cursors.writes, [fixture.firstCheckpoint.cursorValue])
        XCTAssertEqual(
            try fixture.pendingGenerations.loadPendingObserverTypeCodeGenerations(),
            [:]
        )
        XCTAssertNil(try sleep.loadPendingTransition())
        XCTAssertEqual(try sleep.loadManifest(), sleepManifest)
    }

    func testAcknowledgedFIFOHeadFinalizesBeforeLargeLaterBacklogIsPublished() async throws {
        let fixture = try ForegroundReplayFixture()
        defer { fixture.removeTemporaryStores() }
        try fixture.stage(fixture.first, through: .providerObserved)
        _ = try fixture.publishAck(for: fixture.first)
        let backlogCount = ProcessInfo.processInfo.environment["HEALTH_BRIDGE_FIFO_STRESS"] == "1" ? 128 : 2
        let backlog = try fixture.outbox.enqueueSequence(
            Array(repeating: fixture.payload, count: backlogCount),
            receiverIdentity: fixture.binding
        )
        XCTAssertEqual(backlog.count, backlogCount)
        let lastBacklogItem = try XCTUnwrap(backlog.last)

        var lifecycle: [String] = []
        fixture.observe = { _, _ in
            lifecycle.append("later-published")
            return false
        }
        let summary = try await fixture.delivery().deliverPending { _ in
            lifecycle.append("head-finalized")
        }

        XCTAssertEqual(lifecycle.first, "head-finalized")
        XCTAssertFalse(lifecycle.dropFirst().isEmpty)
        XCTAssertTrue(lifecycle.dropFirst().allSatisfy { $0 == "later-published" })
        XCTAssertEqual(summary.attemptedCount, backlogCount + 2)
        XCTAssertEqual(summary.finalizedCount, 1)
        XCTAssertEqual(summary.waitingCount, backlogCount + 1)
        XCTAssertEqual(
            try fixture.outbox.deliveryState(for: fixture.first.id)?.phase,
            .committedFinalized
        )
        XCTAssertEqual(
            try fixture.outbox.deliveryState(for: lastBacklogItem.id)?.phase,
            .published
        )
    }

    func testForegroundPriorityFinalizesExactHeadBeforeUnreadableLaterPayload() async throws {
        let fixture = try ForegroundReplayFixture()
        defer { fixture.removeTemporaryStores() }
        try fixture.stage(fixture.first, through: .providerObserved)
        _ = try fixture.publishAck(for: fixture.first)
        try Data("synthetic-invalid-later-payload".utf8).write(to: fixture.second.fileURL)
        var finalizationCount = 0

        do {
            _ = try await fixture.delivery().deliverPending { _ in
                finalizationCount += 1
            }
            XCTFail("The unreadable later payload must still fail ordinary preparation")
        } catch is DecodingError {}

        XCTAssertEqual(finalizationCount, 1)
        XCTAssertEqual(
            try fixture.outbox.deliveryState(for: fixture.first.id)?.phase,
            .committedFinalized
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.first.fileURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.second.fileURL.path))
        XCTAssertEqual(fixture.cursors.writes, [fixture.firstCheckpoint.cursorValue])
    }

    func testForegroundPriorityFinalizesHeadBeforeCorruptLaterMailboxArtifacts() async throws {
        let manager = ReplayValidationFileManager()
        let fixture = try ForegroundReplayFixture(fileManager: manager)
        defer { fixture.removeTemporaryStores() }
        try await fixture.publishPending()
        _ = try fixture.publishAck(for: fixture.first)
        var corruptLaterPayload = try Data(contentsOf: fixture.second.fileURL)
        corruptLaterPayload.append(0x20)
        try corruptLaterPayload.write(to: fixture.second.fileURL)
        manager.reset()
        var finalizationCount = 0
        var traversalAtFinalization: (payload: Int, envelope: Int)?

        do {
            _ = try await fixture.delivery().deliverPending { _ in
                finalizationCount += 1
                traversalAtFinalization = manager.outboxEntryCounts()
            }
            XCTFail("Ordinary delivery must reject the corrupt later bound payload")
        } catch FileOutboxMailboxError.finalizationConflict {}

        XCTAssertEqual(finalizationCount, 1)
        XCTAssertEqual(traversalAtFinalization?.payload, 0)
        XCTAssertEqual(traversalAtFinalization?.envelope, 0)
        XCTAssertGreaterThan(manager.outboxEntryCounts().payload, 0)
        XCTAssertGreaterThan(manager.outboxEntryCounts().envelope, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.first.fileURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.second.fileURL.path))
        XCTAssertEqual(fixture.cursors.writes, [fixture.firstCheckpoint.cursorValue])
    }

    func testForegroundPriorityWithoutExactHeadAckDefersUnrelatedScanFailureUntilAfterPublication() async throws {
        let fixture = try ForegroundReplayFixture()
        defer { fixture.removeTemporaryStores() }
        try fixture.stage(fixture.first, through: .providerObserved)
        try fixture.stage(fixture.second, through: .published)
        _ = try fixture.publishEarlierCanonicalNoise(count: 1)
        var candidateOpenCount = 0
        fixture.ackScanFault = { boundary in
            guard boundary == .beforeCandidateOpen else { return }
            candidateOpenCount += 1
            if candidateOpenCount == 1 {
                throw MailboxAckScannerError.unsafeMailbox
            }
        }
        var publishedLaterItem = false
        fixture.observe = { _, _ in
            publishedLaterItem = true
            return false
        }

        do {
            _ = try await fixture.delivery().deliverPending()
            XCTFail("The ordinary broad scan fault must remain visible")
        } catch let error as ProductionMailboxDeliveryPhaseError {
            XCTAssertEqual(error, .scanAck)
        }

        XCTAssertEqual(candidateOpenCount, 1)
        XCTAssertTrue(publishedLaterItem)
        XCTAssertEqual(
            try fixture.outbox.deliveryState(for: fixture.first.id)?.phase,
            .providerObserved
        )
        XCTAssertEqual(
            try fixture.outbox.deliveryState(for: fixture.second.id)?.phase,
            .published
        )
    }

    func testForegroundPriorityCommittedHeadBeyondBroadScanCapPreservesCleanupAndDiagnostics() async throws {
        let fixture = try ForegroundReplayFixture()
        defer { fixture.removeTemporaryStores() }
        try await fixture.publishPending()
        _ = try fixture.publishEarlierCanonicalNoise(count: MailboxAckScanner.maximumScanFiles)
        let acknowledgment = try fixture.publishAck(for: fixture.first)
        let ackLane = try XCTUnwrap(fixture.locator.lanes[.acks])
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o500],
            ofItemAtPath: ackLane.path
        )
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o700],
                ofItemAtPath: ackLane.path
            )
        }

        let summary = try await fixture.delivery().deliverPending()

        XCTAssertEqual(summary.finalizedCount, 1)
        XCTAssertEqual(summary.ackCleanupFailureCount, 1)
        XCTAssertEqual(summary.scannedFinalCount, MailboxAckScanner.maximumScanFiles + 1)
        XCTAssertGreaterThan(summary.scannedByteCount, 0)
        XCTAssertEqual(summary.quarantine.records.count, 1_000)
        XCTAssertEqual(
            summary.quarantine.suppressedCount,
            MailboxAckScanner.maximumScanFiles - 1_000
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: acknowledgment.url.path))
        XCTAssertEqual(
            try fixture.outbox.deliveryState(for: fixture.first.id)?.phase,
            .committedFinalized
        )
    }

    func testForegroundPriorityInCapCleanupFailureCountsExactAckOnce() async throws {
        let fixture = try ForegroundReplayFixture()
        defer { fixture.removeTemporaryStores() }
        try await fixture.publishPending()
        let acknowledgment = try fixture.publishAck(for: fixture.first)
        let ackLane = try XCTUnwrap(fixture.locator.lanes[.acks])
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o500],
            ofItemAtPath: ackLane.path
        )
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o700],
                ofItemAtPath: ackLane.path
            )
        }
        var finalizationCount = 0

        let summary = try await fixture.delivery().deliverPending { _ in
            finalizationCount += 1
        }

        XCTAssertEqual(finalizationCount, 1)
        XCTAssertEqual(summary.finalizedCount, 1)
        XCTAssertEqual(summary.ackCleanupFailureCount, 1)
        XCTAssertEqual(summary.scannedFinalCount, 1)
        XCTAssertEqual(summary.scannedByteCount, Int64(acknowledgment.bytes.count))
        XCTAssertTrue(summary.quarantine.records.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: acknowledgment.url.path))
    }

    func testForegroundPriorityTerminalNackIsCountedOnce() async throws {
        let fixture = try ForegroundReplayFixture()
        defer { fixture.removeTemporaryStores() }
        try await fixture.publishPending()
        _ = try fixture.publishAck(
            for: fixture.first,
            receipt: terminalReceipt(payload: fixture.payload)
        )
        var finalizationCount = 0

        let summary = try await fixture.delivery().deliverPending { _ in
            finalizationCount += 1
        }

        XCTAssertEqual(summary.finalizedCount, 0)
        XCTAssertEqual(summary.terminalCount, 1)
        XCTAssertEqual(finalizationCount, 0)
        XCTAssertEqual(
            try fixture.outbox.deliveryState(for: fixture.first.id)?.phase,
            .terminalFailure
        )
        XCTAssertEqual(
            try fixture.outbox.deliveryState(for: fixture.second.id)?.phase,
            .providerObserved
        )
    }

    func testInOrderCommittedAcknowledgmentsFinalizeFIFOAndDuplicateReplayIsIdempotent() async throws {
        let fixture = try ForegroundReplayFixture()
        defer { fixture.removeTemporaryStores() }
        try await fixture.publishPending()

        let firstAck = try fixture.publishAck(for: fixture.first)
        let firstSummary = try await fixture.delivery().deliverPending()
        XCTAssertEqual(firstSummary.finalizedCount, 1)
        XCTAssertEqual(firstSummary.waitingCount, 1)
        XCTAssertEqual(try fixture.outbox.pendingItems().map(\.id), [fixture.second.id])
        XCTAssertEqual(try fixture.outbox.deliveryState(for: fixture.first.id)?.phase, .committedFinalized)
        XCTAssertEqual(fixture.cursors.writes, [fixture.firstCheckpoint.cursorValue])
        XCTAssertEqual(try fixture.currentCursor(), fixture.firstCheckpoint.cursorValue)
        XCTAssertTrue(fixture.proofs.hasUploadedRecords(lane: .steps, receiverBindingID: fixture.binding))
        XCTAssertFalse(fixture.proofs.hasUploadedRecords(lane: .workouts, receiverBindingID: fixture.binding))
        XCTAssertEqual(try Data(contentsOf: fixture.second.fileURL), fixture.payload)

        let secondAck = try fixture.publishAck(for: fixture.second)
        let secondSummary = try await fixture.delivery().deliverPending()
        XCTAssertEqual(secondSummary.finalizedCount, 1)
        try fixture.assertCompleted()

        try firstAck.bytes.write(to: firstAck.url, options: [.withoutOverwriting])
        try secondAck.bytes.write(to: secondAck.url, options: [.withoutOverwriting])
        let before = try fixture.states()
        let duplicate = try await fixture.delivery().deliverPending()
        XCTAssertEqual(duplicate.scannedFinalCount, 2)
        XCTAssertEqual(duplicate.attemptedCount, 0)
        XCTAssertEqual(duplicate.finalizedCount, 0)
        XCTAssertEqual(duplicate.waitingCount, 0)
        XCTAssertEqual(duplicate.ackCleanupFailureCount, 0)
        XCTAssertEqual(try fixture.states(), before)
        try fixture.assertCompleted()
    }

    func testLaterAcknowledgmentWaitsWithoutOutOfOrderFinalizationThenCompletesFIFO() async throws {
        let fixture = try ForegroundReplayFixture()
        defer { fixture.removeTemporaryStores() }
        try await fixture.publishPending()
        let laterAck = try fixture.publishAck(for: fixture.second)

        do {
            let waiting = try await fixture.delivery().deliverPending()
            XCTAssertEqual(waiting.finalizedCount, 0)
            XCTAssertEqual(waiting.waitingCount, 2)
        } catch {
            XCTFail("A later authenticated ACK must wait without attempting FIFO finalization: \(error)")
        }
        try fixture.assertWaitingForFirst()
        XCTAssertEqual(try Data(contentsOf: laterAck.url), laterAck.bytes)

        _ = try fixture.publishAck(for: fixture.first)
        let completed = try await fixture.delivery().deliverPending()
        XCTAssertEqual(completed.finalizedCount, 2)
        XCTAssertEqual(completed.waitingCount, 0)
        try fixture.assertCompleted()
    }

    func testVerifiedSleepHeadReplaysAfterJournalClearAndCursorFailure() async throws {
        let fixture = try ForegroundReplayFixture()
        defer { fixture.removeTemporaryStores() }
        let url = fixture.root.appendingPathComponent("sleep.json")
        let sleep = try FileSleepSyncManifestStore(fileURL: url)
        let generation = fixture.settings.receiverSettingsGenerationToken
        let manifest = SleepSyncBatchFactory.makeManifestReservation(
            receiverSettingsGeneration: generation, historyDepth: .allAvailable, historyStartDate: nil, baselineResetEpoch: 17
        )
        try sleep.savePendingTransition(.init(payload: fixture.payload, manifest: manifest, receiverBindingID: fixture.binding,
                                              connectionGeneration: generation, outboxItemID: fixture.first.id))
        _ = try await fixture.delivery(sleepStore: sleep).deliverPending()
        let firstAck = try fixture.publishAck(for: fixture.first)
        _ = try fixture.publishAck(for: fixture.second)
        fixture.cursors.rejectWrites = true
        do {
            _ = try await fixture.delivery(sleepStore: sleep).deliverPending(onNewFinalization: { _ in })
            XCTFail("Expected cursor finalization to stop")
        } catch let error as ProductionMailboxItemDeliveryError {
            XCTAssertEqual(error.itemID, fixture.first.id)
            XCTAssertEqual(error.phase, .consumeAck)
        }
        XCTAssertNil(try sleep.loadPendingTransition())
        XCTAssertEqual(try sleep.loadManifest(), manifest)
        let state = try XCTUnwrap(fixture.outbox.deliveryState(for: fixture.first.id))
        XCTAssertEqual(state.phase, .ackVerified)
        XCTAssertEqual(state.ownership?.resetEpoch, 17)
        XCTAssertNotNil(state.committedReceipt)
        try FileManager.default.removeItem(at: firstAck.url)

        fixture.cursors.rejectWrites = false
        try fixture.reopenOutbox()
        let reopened = try FileSleepSyncManifestStore(fileURL: url)
        let summary = try await fixture.delivery(sleepStore: reopened).deliverPending()
        XCTAssertEqual(summary.finalizedCount, 2)
        try fixture.assertCompleted()
        XCTAssertEqual(try reopened.loadManifest(), manifest)
    }

    func testVerifiedSleepHeadDoesNotRetireWhenCommittedManifestIsMalformed() async throws {
        let fixture = try ForegroundReplayFixture()
        defer { fixture.removeTemporaryStores() }
        let url = fixture.root.appendingPathComponent("sleep.json")
        let sleep = try FileSleepSyncManifestStore(fileURL: url)
        let generation = fixture.settings.receiverSettingsGenerationToken
        let manifest = SleepSyncBatchFactory.makeManifestReservation(
            receiverSettingsGeneration: generation, historyDepth: .allAvailable,
            historyStartDate: nil, baselineResetEpoch: 17
        )
        try sleep.savePendingTransition(.init(
            payload: fixture.payload, manifest: manifest,
            receiverBindingID: fixture.binding, connectionGeneration: generation,
            outboxItemID: fixture.first.id
        ))
        _ = try await fixture.delivery(sleepStore: sleep).publishPendingFIFOHead()
        let firstAck = try fixture.publishAck(for: fixture.first)
        fixture.cursors.rejectWrites = true
        do {
            _ = try await fixture.delivery(sleepStore: sleep).deliverPending(onNewFinalization: { _ in })
            XCTFail("Expected cursor finalization to stop")
        } catch let error as ProductionMailboxItemDeliveryError {
            XCTAssertEqual(error.itemID, fixture.first.id)
            XCTAssertEqual(error.phase, .consumeAck)
        }
        XCTAssertNil(try sleep.loadPendingTransition())
        XCTAssertEqual(try sleep.loadManifest(), manifest)
        XCTAssertEqual(try fixture.outbox.deliveryState(for: fixture.first.id)?.phase, .ackVerified)
        try FileManager.default.removeItem(at: firstAck.url)
        try Data("not-json".utf8).write(to: url)

        fixture.cursors.rejectWrites = false
        try fixture.reopenOutbox()
        let reopened = try FileSleepSyncManifestStore(fileURL: url)
        do {
            _ = try await fixture.delivery(sleepStore: reopened).reconcilePendingFIFOHeadAcknowledgment(
                afterAcknowledgmentCheckpoint: nil, onNewFinalization: { _ in }
            )
            XCTFail("Expected malformed committed Sleep state to block retirement")
        } catch let error as ProductionMailboxItemDeliveryError {
            XCTAssertEqual(error.itemID, fixture.first.id)
            XCTAssertEqual(error.phase, .consumeAck)
        }
        XCTAssertNotNil(try fixture.outbox.pendingItem(id: fixture.first.id))
        XCTAssertEqual(try fixture.outbox.deliveryState(for: fixture.first.id)?.phase, .ackVerified)
        XCTAssertEqual(try Data(contentsOf: fixture.first.fileURL), fixture.payload)
        XCTAssertTrue(fixture.cursors.writes.isEmpty)
    }

    func testVerifiedSleepHeadRequiresSleepStoreBeforeRetiringPayload() async throws {
        let fixture = try ForegroundReplayFixture()
        defer { fixture.removeTemporaryStores() }
        let url = fixture.root.appendingPathComponent("sleep.json")
        let sleep = try FileSleepSyncManifestStore(fileURL: url)
        let generation = fixture.settings.receiverSettingsGenerationToken
        let manifest = SleepSyncBatchFactory.makeManifestReservation(
            receiverSettingsGeneration: generation, historyDepth: .allAvailable,
            historyStartDate: nil, baselineResetEpoch: 17
        )
        try sleep.savePendingTransition(.init(
            payload: fixture.payload, manifest: manifest,
            receiverBindingID: fixture.binding, connectionGeneration: generation,
            outboxItemID: fixture.first.id
        ))
        _ = try await fixture.delivery(sleepStore: sleep).publishPendingFIFOHead()
        let firstAck = try fixture.publishAck(for: fixture.first)
        let components = try fixture.components()
        let event = try XCTUnwrap(components.scanner.scan().events.first)
        let coordinator = OutboxDeliveryCoordinator(
            outbox: fixture.outbox,
            transport: components.transport,
            scanner: components.scanner,
            ownership: OutboxDeliveryOwnershipV1(
                receiverGeneration: generation,
                resetEpoch: 17,
                ackContext: components.ackContext
            ),
            finalizer: OutboxDeliveryCursorFinalizer(
                outbox: fixture.outbox,
                cursorStore: fixture.cursors,
                proofStore: fixture.proofs
            )
        )
        XCTAssertEqual(try coordinator.consume(event, itemID: fixture.first.id), .ackVerified)
        try FileManager.default.removeItem(at: firstAck.url)
        try fixture.reopenOutbox()

        do {
            _ = try await fixture.delivery().reconcilePendingFIFOHeadAcknowledgment(
                afterAcknowledgmentCheckpoint: nil, onNewFinalization: { _ in }
            )
            XCTFail("Expected replay without a Sleep store to stop")
        } catch let error as ProductionMailboxItemDeliveryError {
            XCTAssertEqual(error.itemID, fixture.first.id)
            XCTAssertEqual(error.phase, .consumeAck)
        }
        XCTAssertNotNil(try fixture.outbox.pendingItem(id: fixture.first.id))
        XCTAssertEqual(try sleep.loadPendingTransition()?.outboxItemID, fixture.first.id)
        XCTAssertNil(try sleep.loadManifest())
        XCTAssertTrue(fixture.cursors.writes.isEmpty)
    }

    func testVerifiedSleepHeadReplaysWhileNewerSleepJournalIsPending() async throws {
        let fixture = try ForegroundReplayFixture()
        defer { fixture.removeTemporaryStores() }
        let url = fixture.root.appendingPathComponent("sleep.json")
        let sleep = try FileSleepSyncManifestStore(fileURL: url)
        let generation = fixture.settings.receiverSettingsGenerationToken
        let firstManifest = SleepSyncBatchFactory.makeManifestReservation(
            receiverSettingsGeneration: generation, historyDepth: .allAvailable,
            historyStartDate: nil, baselineResetEpoch: 17
        )
        try sleep.savePendingTransition(.init(
            payload: fixture.payload, manifest: firstManifest,
            receiverBindingID: fixture.binding, connectionGeneration: generation,
            outboxItemID: fixture.first.id
        ))
        _ = try await fixture.delivery(sleepStore: sleep).publishPendingFIFOHead()
        let firstAck = try fixture.publishAck(for: fixture.first)
        fixture.cursors.rejectWrites = true
        do {
            _ = try await fixture.delivery(sleepStore: sleep).deliverPending(onNewFinalization: { _ in })
            XCTFail("Expected cursor finalization to stop")
        } catch let error as ProductionMailboxItemDeliveryError {
            XCTAssertEqual(error.itemID, fixture.first.id)
            XCTAssertEqual(error.phase, .consumeAck)
        }
        XCTAssertNil(try sleep.loadPendingTransition())
        XCTAssertEqual(try sleep.loadManifest(), firstManifest)
        XCTAssertEqual(try fixture.outbox.deliveryState(for: fixture.first.id)?.ownership?.resetEpoch, 17)
        try FileManager.default.removeItem(at: firstAck.url)

        let newerManifest = SleepSyncBatchFactory.makeManifestReservation(
            receiverSettingsGeneration: generation, historyDepth: .allAvailable,
            historyStartDate: nil, baselineResetEpoch: 18
        )
        try sleep.savePendingTransition(.init(
            payload: fixture.payload, manifest: newerManifest,
            receiverBindingID: fixture.binding, connectionGeneration: generation,
            outboxItemID: fixture.second.id
        ))
        try sleep.saveManifest(newerManifest)
        fixture.cursors.rejectWrites = false
        try fixture.reopenOutbox()
        let reopened = try FileSleepSyncManifestStore(fileURL: url)

        let summary = try await fixture.delivery(sleepStore: reopened).reconcilePendingFIFOHeadAcknowledgment(
            afterAcknowledgmentCheckpoint: nil, onNewFinalization: { _ in }
        )
        XCTAssertEqual(summary.finalizedCount, 1)
        XCTAssertNil(try fixture.outbox.pendingItem(id: fixture.first.id))
        XCTAssertNotNil(try fixture.outbox.pendingItem(id: fixture.second.id))
        XCTAssertEqual(try reopened.loadPendingTransition()?.outboxItemID, fixture.second.id)
        XCTAssertEqual(try reopened.loadPendingTransition()?.manifest, newerManifest)
        XCTAssertEqual(try reopened.loadManifest(), newerManifest)
    }

    func testDurablyVerifiedLaterAcknowledgmentReplaysAfterReopenWithProviderCopy() async throws {
        try await assertDurableReplay(removeProviderAck: false)
    }

    func testDurablyVerifiedLaterAcknowledgmentReplaysAfterReopenWithoutProviderCopy() async throws {
        try await assertDurableReplay(removeProviderAck: true)
    }

    private func assertDurableReplay(removeProviderAck: Bool) async throws {
        let fixture = try ForegroundReplayFixture()
        defer { fixture.removeTemporaryStores() }
        try await fixture.publishPending()
        let laterAck = try fixture.publishAck(for: fixture.second)
        let components = try fixture.components()
        let report = try components.scanner.scan()
        XCTAssertEqual(report.events.count, 1)
        let event = try XCTUnwrap(report.events.first)
        XCTAssertEqual(event.classification, .committed)
        XCTAssertEqual(event.envelopeID, try components.transport.finalizedEnvelopeID(itemID: fixture.second.id))
        let coordinator = OutboxDeliveryCoordinator(
            outbox: fixture.outbox,
            transport: components.transport,
            scanner: components.scanner,
            ownership: OutboxDeliveryOwnershipV1(
                receiverGeneration: fixture.settings.receiverSettingsGenerationToken,
                resetEpoch: nil,
                ackContext: components.ackContext
            ),
            finalizer: OutboxDeliveryCursorFinalizer(
                outbox: fixture.outbox,
                cursorStore: fixture.cursors,
                proofStore: fixture.proofs
            )
        )
        XCTAssertEqual(try coordinator.consume(event, itemID: fixture.second.id), .ackVerified)
        let verified = try XCTUnwrap(fixture.outbox.deliveryState(for: fixture.second.id))
        XCTAssertEqual(verified.phase, .ackVerified)
        XCTAssertNotNil(verified.committedReceipt)
        try fixture.assertWaitingForFirst()
        if removeProviderAck {
            try FileManager.default.removeItem(at: laterAck.url)
        }

        try fixture.reopenOutbox()
        XCTAssertEqual(try fixture.outbox.deliveryState(for: fixture.second.id), verified)
        XCTAssertEqual(FileManager.default.fileExists(atPath: laterAck.url.path), !removeProviderAck)
        try fixture.assertWaitingForFirst()
        let stillWaiting = try await fixture.delivery().deliverPending()
        XCTAssertEqual(stillWaiting.finalizedCount, 0)
        XCTAssertEqual(stillWaiting.waitingCount, 2)
        try fixture.assertWaitingForFirst()

        _ = try fixture.publishAck(for: fixture.first)
        let completed = try await fixture.delivery().deliverPending()
        XCTAssertEqual(completed.finalizedCount, 2)
        XCTAssertEqual(completed.waitingCount, 0)
        try fixture.assertCompleted()
        let repeated = try await fixture.delivery().deliverPending()
        XCTAssertEqual(repeated.finalizedCount, 0)
        XCTAssertEqual(repeated.waitingCount, 0)
        try fixture.assertCompleted()
    }
}

@MainActor
final class ProductionMailboxDeliveryAckSelectionTests: XCTestCase {
    func testSmallCanonicalPrefixAllowsSignedAcknowledgmentsToCompleteFIFO() async throws {
        let fixture = try ForegroundReplayFixture()
        defer { fixture.removeTemporaryStores() }
        try await fixture.publishPending()
        let noise = try fixture.publishEarlierCanonicalNoise(count: 4)
        _ = try fixture.publishAck(for: fixture.first)
        _ = try fixture.publishAck(for: fixture.second)
        try fixture.assertAuthenticAcknowledgment(for: fixture.first)
        try fixture.assertAuthenticAcknowledgment(for: fixture.second)

        try await fixture.deliverForegroundOpportunities(count: 4)

        try fixture.assertCompleted()
        try fixture.assertNoiseRemains(noise)
    }

    func testSignedHeadBeyondCanonicalScanCapCompletesFIFOAcrossForegroundOpportunities() async throws {
        let fixture = try ForegroundReplayFixture()
        defer { fixture.removeTemporaryStores() }
        try await fixture.publishPending()
        XCTAssertEqual(MailboxAckScanner.maximumScanFiles, 10_000)
        let noise = try fixture.publishEarlierCanonicalNoise(count: MailboxAckScanner.maximumScanFiles)
        _ = try fixture.publishAck(for: fixture.first)
        _ = try fixture.publishAck(for: fixture.second)
        try fixture.assertAuthenticAcknowledgment(for: fixture.first)
        try fixture.assertAuthenticAcknowledgment(for: fixture.second)

        try await fixture.deliverForegroundOpportunities(count: 4)

        try fixture.assertCompleted()
        try fixture.assertNoiseRemains(noise)
    }

    func testSignedHeadBeyondCapCompletesAfterSameLaneRetriesAndOutboxReopen() async throws {
        let fixture = try ForegroundReplayFixture()
        defer { fixture.removeTemporaryStores() }
        try await fixture.publishPending()
        let noise = try fixture.publishEarlierCanonicalNoise(count: MailboxAckScanner.maximumScanFiles)
        let laterAck = try fixture.publishAck(for: fixture.second)
        try fixture.assertAuthenticAcknowledgment(for: fixture.second)
        let encrypted = try fixture.encryptedLocalFiles()

        for _ in 0 ..< 2 {
            _ = try await fixture.delivery().deliverPending()
            try fixture.assertWaitingForFirst()
            XCTAssertEqual(try fixture.encryptedLocalFiles(), encrypted)
            XCTAssertEqual(try Data(contentsOf: laterAck.url), laterAck.bytes)
        }
        let waitingStates = try fixture.states()
        try fixture.reopenOutbox()
        XCTAssertEqual(try fixture.states(), waitingStates)
        try fixture.assertWaitingForFirst()
        XCTAssertEqual(try fixture.encryptedLocalFiles(), encrypted)

        _ = try fixture.publishAck(for: fixture.first)
        try fixture.assertAuthenticAcknowledgment(for: fixture.first)
        try await fixture.deliverForegroundOpportunities(count: 2)
        let statesBeforeReopen = try fixture.states()
        let pendingBeforeReopen = try fixture.outbox.pendingItems().map(\.id)
        let checkpointBeforeReopen = try fixture.outbox.pendingCursorCheckpoint()
        let cursorBeforeReopen = try fixture.currentCursor()
        let writesBeforeReopen = fixture.cursors.writes
        try fixture.reopenOutbox()
        XCTAssertEqual(try fixture.states(), statesBeforeReopen)
        XCTAssertEqual(try fixture.outbox.pendingItems().map(\.id), pendingBeforeReopen)
        XCTAssertEqual(try fixture.outbox.pendingCursorCheckpoint(), checkpointBeforeReopen)
        XCTAssertEqual(try fixture.currentCursor(), cursorBeforeReopen)
        XCTAssertEqual(fixture.cursors.writes, writesBeforeReopen)
        try await fixture.deliverForegroundOpportunities(count: 2)

        try fixture.assertCompleted()
        try fixture.assertNoiseRemains(noise)
    }

    func testInvalidSignatureForExactHeadBeyondCapPreservesPendingStateAndArtifacts() async throws {
        let fixture = try ForegroundReplayFixture()
        defer { fixture.removeTemporaryStores() }
        try await fixture.publishPending()
        let noise = try fixture.publishEarlierCanonicalNoise(count: MailboxAckScanner.maximumScanFiles)
        let validHead = try fixture.publishAck(for: fixture.first)
        try fixture.assertAuthenticAcknowledgment(for: fixture.first)
        let invalidBytes = try fixture.invalidateAcknowledgmentSignature(at: validHead.url)
        XCTAssertNotEqual(invalidBytes, validHead.bytes)
        let components = try fixture.components()
        let envelopeID = try components.transport.finalizedEnvelopeID(itemID: fixture.first.id)
        let rejected = try components.scanner.scanExact(envelopeID: envelopeID)
        XCTAssertEqual(rejected.scannedFinalCount, 1)
        XCTAssertTrue(rejected.events.isEmpty)
        XCTAssertEqual(rejected.quarantine.records, [.authenticationFailed])
        let states = try fixture.states()
        let encrypted = try fixture.encryptedLocalFiles()

        for _ in 0 ..< 2 {
            _ = try await fixture.delivery().deliverPending()
            XCTAssertEqual(try fixture.states(), states)
            try fixture.assertWaitingForFirst()
            XCTAssertEqual(try fixture.encryptedLocalFiles(), encrypted)
            XCTAssertEqual(try Data(contentsOf: validHead.url), invalidBytes)
        }
        try fixture.reopenOutbox()
        XCTAssertEqual(try fixture.states(), states)
        try fixture.assertWaitingForFirst()
        XCTAssertEqual(try fixture.encryptedLocalFiles(), encrypted)
        try fixture.assertNoiseRemains(noise)
    }
}

@MainActor
final class ProductionMailboxPublicationSafetyTests: XCTestCase {
    func testCancellationJoinsPublicationAndRetriesWithoutRetirement() async {
        let rows = [
            ("foreground", false, false),
            ("background", true, false),
            ("background throwing publisher", true, true),
        ]
        for (label, background, genericError) in rows {
            await checkAsyncRow(label) {
                try await self.assertPublicationInterruption(background: background, genericError: genericError)
            }
        }
    }

    func testCurrentGenericPublicationErrorPreservesPhaseErrorAndRetryableArtifacts() async throws {
        for background in [false, true] {
            try await assertPublicationInterruption(background: background, genericError: true, cancel: false)
        }
    }

    func testForegroundRejectsStaleStateAfterSuccessfulPublication() async {
        for mutation in [Mutation.generation, .ownership] {
            await checkAsyncRow("foreground \(mutation)") {
                try await self.assertStalePublication(background: false, mutation: mutation, genericError: false)
            }
        }
    }

    func testBackgroundRejectsStaleStateAfterPublication() async {
        let rows: [(Mutation, Bool)] = [(.generation, true), (.ownership, true), (.admission, false)]
        for (mutation, genericError) in rows {
            await checkAsyncRow("background \(mutation), publisher threw \(genericError)") {
                try await self.assertStalePublication(background: true, mutation: mutation, genericError: genericError)
            }
        }
    }

    func testForegroundRejectsSameNamePayloadAndEnvelopeTamperingDuringPublication() async throws {
        for mutation in [Mutation.payloadBytes, .envelopeBytes] {
            try await assertStalePublication(background: false, mutation: mutation, genericError: false)
        }
    }

    private func assertPublicationInterruption(
        background: Bool,
        genericError: Bool = false,
        cancel: Bool = true
    ) async throws {
        let barrier = PublicationSafetyBarrier(genericError: genericError)
        let fixture = try ForegroundReplayFixture(
            publisher: PublicationSafetyPublisher(barrier: barrier),
            isCancelled: { withUnsafeCurrentTask { $0?.isCancelled ?? false } }
        )
        defer { fixture.removeTemporaryStores() }
        let delivery = try fixture.delivery()
        let diagnostics = try Self.diagnosticBytes(fixture)
        let operation = Task { @MainActor in
            defer { barrier.recordCompletion() }
            if background {
                _ = try await delivery.publishPendingFIFOHead()
            } else {
                _ = try await delivery.deliverPending()
            }
        }
        barrier.startDriver(cancel: cancel ? operation : nil)
        let result = await operation.result
        try await barrier.joinDriver()
        if cancel {
            assertCancelled(result)
        } else {
            XCTAssertThrowsError(try result.get()) { error in
                XCTAssertEqual(error as? ProductionMailboxDeliveryPhaseError, .initialAdvance)
            }
        }
        XCTAssertTrue(barrier.observation().entered)
        XCTAssertFalse(barrier.observation().completedBeforeRelease)
        XCTAssertEqual(try Self.diagnosticBytes(fixture), diagnostics)
        try assertRetained(fixture)
        XCTAssertEqual(try fixture.outbox.deliveryState(for: fixture.first.id)?.phase, .encrypted)
        XCTAssertNil(try fixture.outbox.mailboxBinding(for: fixture.second.id))
        let envelope = try firstPublishedEnvelope(fixture)

        try fixture.reopenOutbox()
        try assertRetained(fixture)
        XCTAssertEqual(try firstPublishedEnvelope(fixture), envelope)
        if background {
            let retry = try await fixture.delivery().publishPendingFIFOHead()
            XCTAssertEqual(retry.attemptedCount, 1)
            XCTAssertEqual(retry.finalizedCount, 0)
            XCTAssertEqual(retry.waitingCount, 2)
            XCTAssertNil(try fixture.outbox.mailboxBinding(for: fixture.second.id))
        } else {
            let retry = try await fixture.delivery().deliverPending()
            XCTAssertEqual(retry.attemptedCount, 2)
            XCTAssertEqual(retry.finalizedCount, 0)
            XCTAssertEqual(retry.waitingCount, 2)
            try fixture.assertWaitingForFirst()
        }
        try assertRetained(fixture)
        XCTAssertEqual(try fixture.outbox.deliveryState(for: fixture.first.id)?.phase, .providerObserved)
        XCTAssertEqual(try firstPublishedEnvelope(fixture), envelope)
    }

    private enum Mutation: Sendable {
        case generation, ownership, admission, payloadBytes, envelopeBytes
    }

    private func assertStalePublication(background: Bool, mutation: Mutation, genericError: Bool) async throws {
        let barrier = PublicationSafetyBarrier(genericError: genericError)
        let fixture = try ForegroundReplayFixture(publisher: PublicationSafetyPublisher(barrier: barrier))
        defer { fixture.removeTemporaryStores() }
        let capture = PublicationSafetyCapture()
        let delivery = try fixture.delivery()
        let operation = Task { @MainActor in
            defer { barrier.recordCompletion() }
            if background {
                _ = try await delivery.publishPendingFIFOHead()
            } else {
                _ = try await delivery.deliverPending()
            }
        }
        barrier.startDriver(action: {
            let state = try XCTUnwrap(fixture.outbox.deliveryState(for: fixture.first.id))
            XCTAssertEqual(state.phase, .encrypted)
            switch mutation {
            case .generation:
                let previous = fixture.settings.receiverSettingsGenerationToken
                try fixture.settings.invalidateReceiverSettingsGeneration()
                XCTAssertNotEqual(fixture.settings.receiverSettingsGenerationToken, previous)
            case .ownership:
                _ = try fixture.outbox.compareAndSetDeliveryState(
                    itemID: fixture.first.id,
                    expected: state,
                    updated: state.assigning(OutboxDeliveryOwnershipV1(
                        receiverGeneration: "synthetic-replacement-generation",
                        resetEpoch: nil,
                        ackContext: fixture.ackContext
                    ))
                )
            case .payloadBytes, .envelopeBytes:
                capture.pending = try fixture.outbox.pendingItems()
                capture.files = try Self.localFiles(fixture)
                let target: URL
                if case .payloadBytes = mutation {
                    target = fixture.first.fileURL
                } else {
                    let binding = try XCTUnwrap(fixture.outbox.mailboxBinding(for: fixture.first.id))
                    target = fixture.outbox.directoryURL.appendingPathComponent(binding.envelopeFilename)
                }
                let original = try Data(contentsOf: target)
                var changed = original
                changed[changed.count - 1] ^= 1
                try changed.write(to: target, options: .atomic)
                capture.tampered = (target, original, changed)
                return
            case .admission:
                try self.assertRetained(fixture)
                capture.pending = try fixture.outbox.pendingItems()
                let first = try XCTUnwrap(capture.pending?.first)
                let binding = try XCTUnwrap(first.mailboxBinding)
                XCTAssertNil(try fixture.outbox.mailboxBinding(for: fixture.second.id))
                let before = try Self.localFiles(fixture)
                let envelopeURL = fixture.outbox.directoryURL.appendingPathComponent(binding.envelopeFilename)
                let matches = before.filter { $0.key.standardizedFileURL.path == envelopeURL.standardizedFileURL.path }
                XCTAssertEqual(matches.count, 1)
                let bytes = try XCTUnwrap(matches.first?.value)
                XCTAssertEqual(mailboxSHA256(bytes), binding.envelopeSHA256)
                let claims = try DeliveryProtocolV1.inspectDelivery(
                    bytes, senderSigningPublicKey: fixture.ackContext.deviceSigningPublicKey
                )
                XCTAssertEqual(claims.receiverID, fixture.ackContext.receiverID)
                XCTAssertEqual(claims.deviceID, fixture.ackContext.deviceID)
                XCTAssertEqual(claims.connectionGeneration, fixture.ackContext.connectionGeneration)
                XCTAssertEqual(claims.receiverAgreementKeyID, fixture.ackContext.receiverAgreementKeyID)
                XCTAssertEqual(claims.senderSigningKeyID, fixture.ackContext.deviceSigningKeyID)
                XCTAssertEqual(claims.payloadSHA256, binding.payloadSHA256)
                let lane = try XCTUnwrap(fixture.locator.lanes[.deliveries])
                let name = try MailboxLayoutV1.finalFileName(identifier: claims.envelopeID.hexV1, kind: .delivery)
                capture.publication = (lane.appendingPathComponent(name), bytes)
                try FileOutbox.beginDestructiveRecovery(directory: fixture.outbox.directoryURL)
                let after = try Self.localFiles(fixture)
                XCTAssertEqual(after.filter { $0.key.lastPathComponent != ".clear-intent" }, before)
                capture.files = after
                return
            }
            capture.pending = try fixture.outbox.pendingItems()
            capture.files = try Self.localFiles(fixture)
        })
        let result = await operation.result
        try await barrier.joinDriver()
        assertCancelled(result)
        XCTAssertTrue(barrier.observation().entered)
        XCTAssertTrue(barrier.observation().actionBeforeRelease)
        XCTAssertFalse(barrier.observation().completedBeforeRelease)
        if let (target, original, changed) = capture.tampered {
            XCTAssertEqual(try Data(contentsOf: target), changed)
            XCTAssertEqual(fixture.cursors.writes, [])
            try original.write(to: target, options: .atomic)
        }
        if case .admission = mutation {
            XCTAssertEqual(try Self.localFiles(fixture), try XCTUnwrap(capture.files))
            XCTAssertTrue(fixture.outbox.clearIntentIsActive)
            XCTAssertNil(try fixture.currentCursor())
            XCTAssertTrue(fixture.cursors.writes.isEmpty)
            for item in [fixture.first, fixture.second] {
                XCTAssertEqual(try Data(contentsOf: item.fileURL), fixture.payload)
            }
            for lane in CoreLaneUploadProofStore.Lane.allCases {
                XCTAssertFalse(fixture.proofs.hasUploadedRecords(lane: lane, receiverBindingID: fixture.binding))
            }
            let acks = try XCTUnwrap(fixture.locator.lanes[.acks])
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: acks.path).isEmpty)
            let publication = try XCTUnwrap(capture.publication)
            XCTAssertEqual(try Data(contentsOf: publication.url), publication.bytes)
            return
        }
        XCTAssertEqual(try fixture.outbox.pendingItems(), try XCTUnwrap(capture.pending))
        XCTAssertEqual(try Self.localFiles(fixture), try XCTUnwrap(capture.files))
        try assertRetained(fixture)
        XCTAssertEqual(try fixture.outbox.deliveryState(for: fixture.first.id)?.phase, .encrypted)
        XCTAssertNil(try fixture.outbox.mailboxBinding(for: fixture.second.id))
        _ = try firstPublishedEnvelope(fixture)
    }

    private func assertCancelled(_ result: Result<Void, any Error>) {
        switch result {
        case .success:
            XCTFail("Cancelled or stale publication must not report progress")
        case .failure(let error):
            XCTAssertTrue(error is CancellationError, "Expected cancellation, received \(error)")
        }
    }

    private func assertRetained(_ fixture: ForegroundReplayFixture) throws {
        XCTAssertEqual(try fixture.outbox.pendingItems().map(\.id), [fixture.first.id, fixture.second.id])
        XCTAssertEqual(try fixture.outbox.pendingCursorCheckpoint(), fixture.firstCheckpoint)
        XCTAssertNil(try fixture.currentCursor())
        XCTAssertTrue(fixture.cursors.writes.isEmpty)
        for item in [fixture.first, fixture.second] {
            XCTAssertEqual(try Data(contentsOf: item.fileURL), fixture.payload)
        }
        for lane in CoreLaneUploadProofStore.Lane.allCases {
            XCTAssertFalse(fixture.proofs.hasUploadedRecords(lane: lane, receiverBindingID: fixture.binding))
        }
        let acks = try XCTUnwrap(fixture.locator.lanes[.acks])
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: acks.path).isEmpty)
    }

    private func firstPublishedEnvelope(_ fixture: ForegroundReplayFixture) throws -> Data {
        let binding = try XCTUnwrap(fixture.outbox.mailboxBinding(for: fixture.first.id))
        let bytes = try Data(contentsOf: fixture.outbox.directoryURL.appendingPathComponent(binding.envelopeFilename))
        XCTAssertEqual(mailboxSHA256(bytes), binding.envelopeSHA256)
        let envelopeID = try fixture.components().transport.finalizedEnvelopeID(itemID: fixture.first.id)
        let name = try MailboxLayoutV1.finalFileName(identifier: envelopeID.hexV1, kind: .delivery)
        let lane = try XCTUnwrap(fixture.locator.lanes[.deliveries])
        XCTAssertEqual(try Data(contentsOf: lane.appendingPathComponent(name)), bytes)
        return bytes
    }

    private static func localFiles(_ fixture: ForegroundReplayFixture) throws -> [URL: Data] {
        let urls = try FileManager.default.contentsOfDirectory(
            at: fixture.outbox.directoryURL, includingPropertiesForKeys: nil
        )
        var files = try Dictionary(uniqueKeysWithValues: urls.map { ($0, try Data(contentsOf: $0)) })
        if let diagnostics = try diagnosticBytes(fixture) {
            files[fixture.root.appendingPathComponent("diagnostics.json")] = diagnostics
        }
        return files
    }

    private static func diagnosticBytes(_ fixture: ForegroundReplayFixture) throws -> Data? {
        let url = fixture.root.appendingPathComponent("diagnostics.json")
        return FileManager.default.fileExists(atPath: url.path) ? try Data(contentsOf: url) : nil
    }
}

@MainActor
private final class PublicationSafetyCapture {
    var pending: [FileOutboxItem]?
    var files: [URL: Data]?
    var publication: (url: URL, bytes: Data)?
    var tampered: (URL, Data, Data)?
}

private struct PublicationSafetyPublisher: MailboxEnvelopePublishing {
    let barrier: PublicationSafetyBarrier

    func publish(_ envelope: Data, finalName: String, locator: MailboxResolvedLocatorV1) throws -> URL {
        let barrier = barrier
        barrier.beginPublication()
        defer { barrier.endPublication() }
        let publisher = POSIXMailboxEnvelopePublisher { boundary in
            if boundary == .renameTemporary { barrier.blockFirstPublication() }
        }
        let url = try publisher.publish(envelope, finalName: finalName, locator: locator)
        if barrier.takeGenericError() { throw Failure.afterAtomicPublication }
        return url
    }

    private enum Failure: Error {
        case afterAtomicPublication
    }
}

// NSLock protects every mutable field; only synchronization and Sendable task handles
// cross threads. The optional fixture mutation runs and is joined on MainActor.
private final class PublicationSafetyBarrier: @unchecked Sendable {
    private let lock = NSLock()
    private let entered = DispatchSemaphore(value: 0)
    private let release = DispatchSemaphore(value: 0)
    private let actionDone = DispatchSemaphore(value: 0)
    private let completed = DispatchSemaphore(value: 0)
    private let driver = DispatchGroup()
    private let publication = DispatchGroup()
    private var didEnter = false
    private var observedEntry = false
    private var released = false
    private var completedBeforeRelease = false
    private var actionBeforeRelease = false
    private var genericError: Bool
    private var actionTask: Task<Void, any Error>?

    init(genericError: Bool) { self.genericError = genericError }

    func beginPublication() { publication.enter() }

    func endPublication() { publication.leave() }

    func blockFirstPublication() {
        let first = lock.withLock {
            guard !didEnter else { return false }
            didEnter = true
            return true
        }
        guard first else { return }
        entered.signal()
        release.wait()
    }

    func takeGenericError() -> Bool {
        lock.withLock {
            let result = genericError
            genericError = false
            return result
        }
    }

    func recordCompletion() {
        lock.withLock { completedBeforeRelease = !released }
        completed.signal()
    }

    func startDriver(
        cancel operation: Task<Void, any Error>? = nil,
        action: (@MainActor @Sendable () throws -> Void)? = nil
    ) {
        driver.enter()
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            defer { driver.leave() }
            let observed = entered.wait(timeout: .now() + 10) == .success
            lock.withLock { observedEntry = observed }
            if observed {
                operation?.cancel()
                if let action {
                    let task = Task { @MainActor [self] in
                        defer { actionDone.signal() }
                        try action()
                        lock.withLock { actionBeforeRelease = !released }
                    }
                    lock.withLock { actionTask = task }
                    _ = actionDone.wait(timeout: .now() + 5)
                }
                _ = completed.wait(timeout: .now() + 1)
            }
            lock.withLock { released = true }
            release.signal()
        }
    }

    func joinDriver() async throws {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            driver.notify(queue: .global()) { continuation.resume() }
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            publication.notify(queue: .global()) { continuation.resume() }
        }
        let task = lock.withLock { actionTask }
        try await task?.value
    }

    func observation() -> (entered: Bool, actionBeforeRelease: Bool, completedBeforeRelease: Bool) {
        lock.withLock { (observedEntry, actionBeforeRelease, completedBeforeRelease) }
    }
}

@MainActor
final class ProductionMailboxPublicationResponsivenessTests: XCTestCase {
    func testForegroundPublicationKeepsMainActorResponsiveBeforeIORelease() async throws {
        let barrier = PublicationResponsivenessBarrier()
        let fixture = try ForegroundReplayFixture(publisher: POSIXMailboxEnvelopePublisher { boundary in
            if boundary == .renameTemporary { barrier.blockFirstPublication() }
        })
        defer { fixture.removeTemporaryStores() }
        let delivery = try fixture.delivery()
        barrier.startDriver()

        do {
            let summary = try await delivery.deliverPending()
            XCTAssertEqual(summary.attemptedCount, 2)
            XCTAssertEqual(summary.finalizedCount, 0)
            XCTAssertEqual(summary.waitingCount, 2)
            XCTAssertEqual(summary.terminalCount, 0)
        } catch {
            XCTFail("Publication must finish normally after the barrier releases: \(error)")
        }

        await barrier.joinDriver()
        let observation = barrier.observation()
        XCTAssertTrue(observation.entered, "The driver must observe the real atomic publisher boundary")
        XCTAssertTrue(observation.heartbeatRan, "Join the MainActor heartbeat even when it runs after release")
        XCTAssertTrue(observation.heartbeatBeforeRelease, "MainActor must run while publication is still blocked")
        try assertUnacknowledgedPublication(fixture, published: [fixture.first, fixture.second])
    }

    func testBackgroundFIFOHeadPublicationKeepsMainActorResponsiveBeforeIORelease() async throws {
        let barrier = PublicationResponsivenessBarrier()
        let fixture = try ForegroundReplayFixture(publisher: POSIXMailboxEnvelopePublisher { boundary in
            if boundary == .renameTemporary { barrier.blockFirstPublication() }
        })
        defer { fixture.removeTemporaryStores() }
        let delivery = try fixture.delivery()
        barrier.startDriver()

        do {
            let summary = try await delivery.publishPendingFIFOHead()
            XCTAssertEqual(summary.phase, .publishFIFOHead)
            XCTAssertEqual(summary.attemptedCount, 1)
            XCTAssertEqual(summary.finalizedCount, 0)
            XCTAssertEqual(summary.waitingCount, 2)
            XCTAssertEqual(summary.terminalCount, 0)
        } catch {
            XCTFail("Publication must finish normally after the barrier releases: \(error)")
        }

        await barrier.joinDriver()
        let observation = barrier.observation()
        XCTAssertTrue(observation.entered, "The driver must observe the real atomic publisher boundary")
        XCTAssertTrue(observation.heartbeatRan, "Join the MainActor heartbeat even when it runs after release")
        XCTAssertTrue(observation.heartbeatBeforeRelease, "MainActor must run while publication is still blocked")
        try assertUnacknowledgedPublication(fixture, published: [fixture.first])
    }

    func testNonblockingForegroundPublicationPreservesPendingUntilAcknowledgment() async throws {
        let fixture = try ForegroundReplayFixture()
        defer { fixture.removeTemporaryStores() }
        let summary = try await fixture.delivery().deliverPending()
        XCTAssertEqual(summary.attemptedCount, 2)
        XCTAssertEqual(summary.finalizedCount, 0)
        XCTAssertEqual(summary.waitingCount, 2)
        XCTAssertEqual(summary.terminalCount, 0)
        try assertUnacknowledgedPublication(fixture, published: [fixture.first, fixture.second])
        let encrypted = try fixture.encryptedLocalFiles()
        let states = try fixture.states()

        try fixture.reopenOutbox()
        XCTAssertEqual(try fixture.states(), states)
        try assertUnacknowledgedPublication(fixture, published: [fixture.first, fixture.second])
        let repeated = try await fixture.delivery().deliverPending()
        XCTAssertEqual(repeated.finalizedCount, 0)
        XCTAssertEqual(repeated.waitingCount, 2)
        XCTAssertEqual(try fixture.encryptedLocalFiles(), encrypted)
        try assertUnacknowledgedPublication(fixture, published: [fixture.first, fixture.second])

        _ = try fixture.publishAck(for: fixture.first)
        _ = try fixture.publishAck(for: fixture.second)
        let acknowledged = try await fixture.delivery().deliverPending()
        XCTAssertEqual(acknowledged.finalizedCount, 2)
        XCTAssertEqual(acknowledged.waitingCount, 0)
        try fixture.assertCompleted()
    }

    func testNonblockingBackgroundPublicationPreservesFIFOHeadBoundary() async throws {
        let fixture = try ForegroundReplayFixture()
        defer { fixture.removeTemporaryStores() }
        let summary = try await fixture.delivery().publishPendingFIFOHead()
        XCTAssertEqual(summary.phase, .publishFIFOHead)
        XCTAssertEqual(summary.attemptedCount, 1)
        XCTAssertEqual(summary.finalizedCount, 0)
        XCTAssertEqual(summary.waitingCount, 2)
        XCTAssertEqual(summary.terminalCount, 0)
        try assertUnacknowledgedPublication(fixture, published: [fixture.first])
        let firstState = try fixture.outbox.deliveryState(for: fixture.first.id)
        let firstEnvelope = try publishedEnvelope(fixture, item: fixture.first)

        try fixture.reopenOutbox()
        XCTAssertEqual(try fixture.outbox.deliveryState(for: fixture.first.id), firstState)
        try assertUnacknowledgedPublication(fixture, published: [fixture.first])
        let repeated = try await fixture.delivery().publishPendingFIFOHead()
        XCTAssertEqual(repeated.finalizedCount, 0)
        XCTAssertEqual(repeated.waitingCount, 2)
        XCTAssertEqual(try publishedEnvelope(fixture, item: fixture.first), firstEnvelope)
        try assertUnacknowledgedPublication(fixture, published: [fixture.first])
        let noAck = try await fixture.delivery().reconcilePendingFIFOHeadAcknowledgment(
            afterAcknowledgmentCheckpoint: nil
        )
        XCTAssertEqual(noAck.finalizedCount, 0)
        try assertUnacknowledgedPublication(fixture, published: [fixture.first])

        _ = try fixture.publishAck(for: fixture.first)
        let firstAck = try await fixture.delivery().reconcilePendingFIFOHeadAcknowledgment(
            afterAcknowledgmentCheckpoint: nil
        )
        XCTAssertEqual(firstAck.finalizedCount, 1)
        XCTAssertEqual(firstAck.waitingCount, 1)
        XCTAssertEqual(try fixture.outbox.pendingItems().map(\.id), [fixture.second.id])
        XCTAssertEqual(try fixture.outbox.pendingCursorCheckpoint(), fixture.secondCheckpoint)
        XCTAssertEqual(try fixture.outbox.deliveryState(for: fixture.first.id)?.phase, .committedFinalized)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.first.fileURL.path))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: fixture.outbox.directoryURL.appendingPathComponent("\(fixture.first.id).hbe").path
        ))
        XCTAssertEqual(
            try fixture.outbox.deliveryState(for: fixture.second.id),
            FileOutboxDeliveryStateV1.stable(.collected, ownership: nil)
        )
        XCTAssertNil(try fixture.outbox.mailboxBinding(for: fixture.second.id))
        XCTAssertEqual(try Data(contentsOf: fixture.second.fileURL), fixture.payload)
        XCTAssertEqual(fixture.cursors.writes, [fixture.firstCheckpoint.cursorValue])
        XCTAssertEqual(try fixture.currentCursor(), fixture.firstCheckpoint.cursorValue)

        let second = try await fixture.delivery().publishPendingFIFOHead()
        XCTAssertEqual(second.attemptedCount, 1)
        XCTAssertEqual(second.finalizedCount, 0)
        XCTAssertEqual(second.waitingCount, 1)
        XCTAssertEqual(try fixture.outbox.pendingItems().map(\.id), [fixture.second.id])
        XCTAssertEqual(try fixture.outbox.pendingCursorCheckpoint(), fixture.secondCheckpoint)
        XCTAssertEqual(try fixture.outbox.deliveryState(for: fixture.second.id)?.phase, .providerObserved)
        XCTAssertEqual(try Data(contentsOf: fixture.second.fileURL), fixture.payload)
        _ = try publishedEnvelope(fixture, item: fixture.second)
        XCTAssertEqual(fixture.cursors.writes, [fixture.firstCheckpoint.cursorValue])
        XCTAssertEqual(try fixture.currentCursor(), fixture.firstCheckpoint.cursorValue)
        XCTAssertTrue(fixture.proofs.hasUploadedRecords(lane: .steps, receiverBindingID: fixture.binding))
        XCTAssertFalse(fixture.proofs.hasUploadedRecords(lane: .workouts, receiverBindingID: fixture.binding))

        _ = try fixture.publishAck(for: fixture.second)
        let secondAck = try await fixture.delivery().reconcilePendingFIFOHeadAcknowledgment(
            afterAcknowledgmentCheckpoint: nil
        )
        XCTAssertEqual(secondAck.finalizedCount, 1)
        XCTAssertEqual(secondAck.waitingCount, 0)
        try fixture.assertCompleted()
    }

    private func assertUnacknowledgedPublication(
        _ fixture: ForegroundReplayFixture,
        published: [FileOutboxItem]
    ) throws {
        XCTAssertEqual(try fixture.outbox.pendingItems().map(\.id), [fixture.first.id, fixture.second.id])
        XCTAssertEqual(try fixture.outbox.pendingCursorCheckpoint(), fixture.firstCheckpoint)
        XCTAssertNil(try fixture.currentCursor())
        XCTAssertTrue(fixture.cursors.writes.isEmpty)
        var finalNames: [String] = []
        for item in [fixture.first, fixture.second] {
            XCTAssertEqual(try Data(contentsOf: item.fileURL), fixture.payload)
            if published.contains(where: { $0.id == item.id }) {
                XCTAssertEqual(try fixture.outbox.deliveryState(for: item.id)?.phase, .providerObserved)
                _ = try publishedEnvelope(fixture, item: item)
                let envelopeID = try fixture.components().transport.finalizedEnvelopeID(itemID: item.id)
                finalNames.append(try MailboxLayoutV1.finalFileName(identifier: envelopeID.hexV1, kind: .delivery))
            } else {
                XCTAssertEqual(
                    try fixture.outbox.deliveryState(for: item.id),
                    FileOutboxDeliveryStateV1.stable(.collected, ownership: nil)
                )
                XCTAssertNil(try fixture.outbox.mailboxBinding(for: item.id))
                XCTAssertFalse(FileManager.default.fileExists(
                    atPath: fixture.outbox.directoryURL.appendingPathComponent("\(item.id).hbe").path
                ))
            }
        }
        let lane = try XCTUnwrap(fixture.locator.lanes[.deliveries])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: lane.path).sorted(), finalNames.sorted())
        for lane in CoreLaneUploadProofStore.Lane.allCases {
            XCTAssertFalse(fixture.proofs.hasUploadedRecords(lane: lane, receiverBindingID: fixture.binding))
        }
    }

    private func publishedEnvelope(_ fixture: ForegroundReplayFixture, item: FileOutboxItem) throws -> Data {
        let binding = try XCTUnwrap(fixture.outbox.mailboxBinding(for: item.id))
        let bytes = try Data(contentsOf: fixture.outbox.directoryURL.appendingPathComponent(binding.envelopeFilename))
        XCTAssertEqual(mailboxSHA256(bytes), binding.envelopeSHA256)
        let envelopeID = try fixture.components().transport.finalizedEnvelopeID(itemID: item.id)
        let name = try MailboxLayoutV1.finalFileName(identifier: envelopeID.hexV1, kind: .delivery)
        let lane = try XCTUnwrap(fixture.locator.lanes[.deliveries])
        XCTAssertEqual(try Data(contentsOf: lane.appendingPathComponent(name)), bytes)
        return bytes
    }
}

// Only lock-protected observations and thread-safe synchronization objects cross threads;
// the driver and heartbeat never capture the MainActor fixture or production dependencies.
private final class PublicationResponsivenessBarrier: @unchecked Sendable {
    private let lock = NSLock()
    private let entered = DispatchSemaphore(value: 0)
    private let heartbeat = DispatchSemaphore(value: 0)
    private let release = DispatchSemaphore(value: 0)
    private let driver = DispatchGroup()
    private var didEnter = false
    private var driverObservedEntry = false
    private var released = false
    private var heartbeatRan = false
    private var heartbeatBeforeRelease = false
    private var heartbeatTask: Task<Void, Never>?

    func blockFirstPublication() {
        let shouldBlock = lock.withLock {
            guard !didEnter else { return false }
            didEnter = true
            return true
        }
        guard shouldBlock else { return }
        entered.signal()
        release.wait()
    }

    func startDriver() {
        driver.enter()
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            defer { driver.leave() }
            let observedEntry = entered.wait(timeout: .now() + 10) == .success
            lock.withLock { driverObservedEntry = observedEntry }
            if observedEntry {
                let task = Task { @MainActor [self] in
                    lock.withLock {
                        heartbeatRan = true
                        heartbeatBeforeRelease = !released
                    }
                    heartbeat.signal()
                }
                lock.withLock { heartbeatTask = task }
                // This deadline only bounds a blocked test; success requires the heartbeat
                // to record execution before the driver releases the actual publisher.
                _ = heartbeat.wait(timeout: .now() + 5)
            }
            lock.withLock { released = true }
            release.signal()
        }
    }

    func joinDriver() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            driver.notify(queue: .global()) { continuation.resume() }
        }
        let task = lock.withLock { heartbeatTask }
        await task?.value
    }

    func observation() -> (entered: Bool, heartbeatRan: Bool, heartbeatBeforeRelease: Bool) {
        lock.withLock { (driverObservedEntry, heartbeatRan, heartbeatBeforeRelease) }
    }
}

@MainActor
private final class ForegroundReplayFixture {
    let root: URL
    let suiteName: String
    let defaults: UserDefaults
    let settings: ReceiverSettingsStore
    let proofs: CoreLaneUploadProofStore
    let pendingGenerations: BackgroundSyncSettingsStore
    let cursors = ReplayCursorStore()
    let keyStore: MailboxKeyStore
    let identity: MailboxConnectionIdentityV1
    let ackContext: MailboxAckContext
    let receiverSigning: Curve25519.Signing.PrivateKey
    let receiverAgreement: Curve25519.KeyAgreement.PrivateKey
    let locator: MailboxResolvedLocatorV1
    let payload: Data
    let firstCheckpoint: FileOutboxCursorCheckpoint
    let secondCheckpoint: FileOutboxCursorCheckpoint
    let first: FileOutboxItem
    let second: FileOutboxItem
    private(set) var outbox: FileOutbox
    private let envelopeIDs = ReplayEnvelopeIDs()
    private let publisher: any MailboxEnvelopePublishing
    private let isCancelled: () -> Bool
    var prepareCandidate: MailboxAckScanner.PrepareCandidate = MailboxAckScanner.prepareCandidateForBoundedRead
    var ackScanFault: MailboxAckScanner.Fault = { _ in }
    var observe: MailboxTransport.Observe = { url, digest in
        mailboxSHA256(try Data(contentsOf: url)) == digest
    }

    var binding: String { identity.opaqueBinding }

    init(
        publisher: any MailboxEnvelopePublishing = POSIXMailboxEnvelopePublisher(),
        isCancelled: @escaping () -> Bool = { false },
        fileManager: FileManager = .default,
        includesPendingGenerationRetirement: Bool = false,
        pendingGenerationRetirementTypeCode: String = "steps",
        fileBackedObservers: Bool = true
    ) throws {
        self.publisher = publisher
        self.isCancelled = isCancelled
        let runID = UUID().uuidString
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ProductionMailboxDeliveryReplayTests-\(runID)")
        let suiteName = "ProductionMailboxDeliveryReplayTests.\(runID)"
        self.suiteName = suiteName
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        settings = ReceiverSettingsStore(
            userDefaults: defaults,
            tokenStore: ReplayTokenStore(),
            preCutoverBackupStore: ReplayTokenStore()
        )
        proofs = CoreLaneUploadProofStore(userDefaults: defaults)
        let pendingGenerations = BackgroundSyncSettingsStore(
            userDefaults: defaults,
            observerDirtinessStore: fileBackedObservers ? FileBackgroundObserverDirtinessStore(
                fileURL: root.appendingPathComponent("pending-generations.json")
            ) : nil
        )
        self.pendingGenerations = pendingGenerations
        keyStore = MailboxKeyStore(
            service: "synthetic.foreground-replay.\(runID)",
            keychain: RepairSyntheticMailboxKeychain()
        )
        let device = try keyStore.loadOrCreate()
        receiverSigning = try DeliveryProtocolV1TestSupport.signingKey("synthetic-replay-receiver-signing")
        receiverAgreement = try DeliveryProtocolV1TestSupport.agreementKey("synthetic-replay-receiver-agreement")
        let receiverID = Data(repeating: 0x71, count: 16)
        let deviceID = Data(repeating: 0x72, count: 16)
        identity = MailboxConnectionIdentityV1(
            receiverID: receiverID.hexV1,
            deviceID: deviceID.hexV1,
            devicePrincipal: "synthetic-replay-device",
            deviceSigningKeyID: device.signingKeyID,
            deviceAgreementKeyID: device.agreementKeyID,
            receiverSigningKeyID: try DeliveryProtocolV1.keyID(
                algorithm: "ed25519", publicKey: receiverSigning.publicKey.rawRepresentation
            ),
            receiverAgreementKeyID: try DeliveryProtocolV1.keyID(
                algorithm: "x25519", publicKey: receiverAgreement.publicKey.rawRepresentation
            ),
            receiverSigningPublicKey: receiverSigning.publicKey.rawRepresentation.base64URLEncodedString(),
            receiverAgreementPublicKey: receiverAgreement.publicKey.rawRepresentation.base64URLEncodedString(),
            opaqueBinding: Data(repeating: 0x73, count: 32).base64URLEncodedString(),
            connectionGeneration: 1
        )
        try settings.saveMailboxPairing(
            receiverURLString: "http://127.0.0.1:8765/v1/batches",
            bearerToken: "synthetic-unused-replay-token",
            mailboxIdentity: identity,
            expectedGeneration: settings.receiverSettingsGenerationToken
        )
        ackContext = MailboxAckContext(
            receiverID: receiverID,
            deviceID: deviceID,
            receiverBindingID: identity.opaqueBinding,
            connectionGeneration: 1,
            deviceAgreementPrivateKey: try keyStore.agreementPrivateKey(),
            deviceAgreementKeyID: device.agreementKeyID,
            receiverSigningPublicKey: receiverSigning.publicKey,
            receiverSigningKeyID: identity.receiverSigningKeyID,
            receiverAgreementPublicKey: receiverAgreement.publicKey,
            receiverAgreementKeyID: identity.receiverAgreementKeyID,
            deviceSigningPublicKey: try Curve25519.Signing.PublicKey(rawRepresentation: device.signingPublicKey),
            deviceSigningKeyID: device.signingKeyID
        )
        let provider = root.appendingPathComponent("provider")
        try FileManager.default.createDirectory(
            at: provider, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        locator = try MailboxLocatorV1.resolveIsolated(
            providerRoot: provider,
            containerIdentifier: "synthetic.foreground-replay",
            receiverComponent: identity.receiverID,
            deviceComponent: identity.deviceID,
            localRecordURL: root.appendingPathComponent("local/locator.json")
        )
        payload = try DeliveryProtocolV1TestSupport.data(
            DeliveryProtocolV1TestSupport.fixture("python").plaintext
        )
        outbox = try FileOutbox(directory: root.appendingPathComponent("outbox"), fileManager: fileManager)
        outbox.automaticSyncDiagnosticStore = AutomaticSyncDiagnosticStore(
            fileURL: root.appendingPathComponent("diagnostics.json")
        )
        firstCheckpoint = FileOutboxCursorCheckpoint(
            receiverIdentity: identity.opaqueBinding,
            sourceKey: "synthetic-replay-source",
            cursorKind: "synthetic-anchor",
            cursorValue: "synthetic-first-cursor",
            coreLaneUploadProof: .steps
        )
        secondCheckpoint = FileOutboxCursorCheckpoint(
            receiverIdentity: identity.opaqueBinding,
            sourceKey: firstCheckpoint.sourceKey,
            cursorKind: firstCheckpoint.cursorKind,
            cursorValue: "synthetic-second-cursor",
            coreLaneUploadProof: .workouts
        )
        let firstRetirements: [String: Int]
        if includesPendingGenerationRetirement {
            try pendingGenerations.markPendingObserverTypeCodes([pendingGenerationRetirementTypeCode])
            firstRetirements = [
                pendingGenerationRetirementTypeCode: try XCTUnwrap(
                    pendingGenerations.loadPendingObserverTypeCodeGenerations()[pendingGenerationRetirementTypeCode]
                ),
            ]
        } else {
            firstRetirements = [:]
        }
        let firstItems = try outbox.enqueueSequence(
            [payload], receiverIdentity: identity.opaqueBinding,
            cursorCheckpoint: firstCheckpoint,
            pendingGenerationRetirements: firstRetirements
        )
        first = try XCTUnwrap(firstItems.first)
        let secondItems = try outbox.enqueueSequence(
            [payload], receiverIdentity: identity.opaqueBinding, cursorCheckpoint: secondCheckpoint
        )
        second = try XCTUnwrap(secondItems.first)
    }

    func removeTemporaryStores() {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: root)
    }

    func reopenOutbox() throws {
        outbox = try FileOutbox(directory: root.appendingPathComponent("outbox"))
        outbox.automaticSyncDiagnosticStore = AutomaticSyncDiagnosticStore(
            fileURL: root.appendingPathComponent("diagnostics.json")
        )
    }

    func stageDailyRaw() async throws -> FileOutboxItem {
        try await publishPending()
        _ = try publishAck(for: first)
        _ = try publishAck(for: second)
        _ = try await delivery().deliverPending()
        let type = "basal_energy"
        try pendingGenerations.markPendingObserverTypeCodes([type])
        let observer = try XCTUnwrap(pendingGenerations.loadPendingObserverTypeCodeGenerations()[type])
        let raw = try enqueueDailyRaw(type: type, observer: observer)
        let bytes = try Data(contentsOf: raw.fileURL)
        try stage(raw, through: .providerObserved)
        _ = try publishAck(for: raw, receipt: committedReceipt(payload: bytes))
        return raw
    }

    func enqueueDailyRaw(type: String, observer: Int) throws -> FileOutboxItem {
        let connection = settings.receiverSettingsGenerationToken
        let start = Date(timeIntervalSince1970: 172_800)
        let end = start.addingTimeInterval(60)
        let batch = try XCTUnwrap(GenericQuantitySyncBatchFactory.makeAnchoredQuantityBatches(
            changes: HealthKitAnchoredQuantityChanges(
                typeCode: type, samples: [HealthKitQuantitySampleSummary(uuid: UUID(), typeCode: type, start: start, end: end, value: 1)],
                deletedSamples: [], anchorCursorValue: "synthetic-raw", windowStart: start, windowEnd: end
            ), generatedAt: end
        ).first)
        let bytes = try HealthBridgeBatchEncoder().encode(batch)
        let cursor = try XCTUnwrap(batch.sync.cursors.first)
        return try XCTUnwrap(outbox.enqueueSequence(
            [bytes], receiverIdentity: binding,
            cursorCheckpoint: FileOutboxCursorCheckpoint(
                receiverIdentity: binding, sourceKey: cursor.sourceKey, cursorKind: cursor.cursorKind, cursorValue: cursor.cursorValue
            ),
            mailboxDailyProjectionWork: .raw(typeCode: type, observerGeneration: observer, connectionGeneration: connection)
        ).first)
    }

    func acceptDailyRaw() async throws -> MailboxDailyProjectionTurn {
        let raw = try await stageDailyRaw()
        _ = try await delivery().deliverPending()
        let turn = try XCTUnwrap(outbox.mailboxDailyProjectionTurn(
            typeCode: "basal_energy", receiverIdentity: binding, connectionGeneration: settings.receiverSettingsGenerationToken
        ))
        XCTAssertEqual(turn.rawItemID, raw.id)
        return turn
    }

    func components() throws -> ProductionMailboxComponents {
        let locator = locator
        let envelopeIDs = envelopeIDs
        let lookup = FileOutboxMailboxAckLookup(
            outbox: outbox, deviceSigningPublicKey: ackContext.deviceSigningPublicKey
        )
        let transport = MailboxTransport(
            outbox: outbox,
            context: MailboxTransportContext(
                receiverID: ackContext.receiverID,
                deviceID: ackContext.deviceID,
                receiverBindingID: binding,
                connectionGeneration: ackContext.connectionGeneration,
                receiverAgreementPublicKey: ackContext.receiverAgreementPublicKey,
                receiverAgreementKeyID: ackContext.receiverAgreementKeyID,
                deviceSigningPublicKey: ackContext.deviceSigningPublicKey,
                deviceSigningKeyID: ackContext.deviceSigningKeyID
            ),
            sealer: DeliveryProtocolMailboxEnvelopeSealer(keyStore: keyStore),
            locate: { locator },
            publisher: publisher,
            envelopeID: { envelopeIDs.next() },
            nowMilliseconds: { 1_782_000_000_123 },
            isCancelled: isCancelled,
            observe: observe
        )
        return ProductionMailboxComponents(
            identity: identity,
            deviceSigningPublicKey: ackContext.deviceSigningPublicKey,
            ackContext: ackContext,
            transport: transport,
            ackLookup: lookup,
            scanner: MailboxAckScanner(
                context: ackContext,
                lookup: lookup,
                locate: { locator },
                fault: ackScanFault, prepareCandidate: prepareCandidate
            ),
            locate: { locator }
        )
    }

    func delivery(sleepStore: FileSleepSyncManifestStore? = nil) throws -> ProductionMailboxDelivery {
        let components = try components()
        return ProductionMailboxDelivery(
            settingsStore: settings,
            outbox: outbox,
            cursorStore: cursors,
            proofStore: proofs,
            pendingGenerationStore: pendingGenerations,
            sleepStore: sleepStore,
            keyStore: keyStore,
            componentsFactory: { components }
        )
    }

    func stage(_ item: FileOutboxItem, through phase: OutboxDeliveryPhase) throws {
        let components = try components()
        let coordinator = OutboxDeliveryCoordinator(
            outbox: outbox, transport: components.transport, scanner: components.scanner,
            ownership: OutboxDeliveryOwnershipV1(
                receiverGeneration: settings.receiverSettingsGenerationToken, resetEpoch: nil, ackContext: ackContext
            ),
            finalizer: OutboxDeliveryCursorFinalizer(
                outbox: outbox, cursorStore: cursors, proofStore: proofs, pendingGenerationStore: nil
            )
        )
        var state = try coordinator.ownedState(itemID: item.id)
        for _ in 0 ..< 3 where state.phase != phase {
            state = try coordinator.advance(itemID: item.id)
        }
        XCTAssertEqual(state.phase, phase)
    }

    func publishPending() async throws {
        let summary = try await delivery().deliverPending()
        XCTAssertEqual(summary.attemptedCount, 2)
        XCTAssertEqual(summary.finalizedCount, 0)
        XCTAssertEqual(summary.waitingCount, 2)
        XCTAssertEqual(try states().map(\.phase), [.providerObserved, .providerObserved])
        let components = try components()
        XCTAssertNotEqual(
            try components.transport.finalizedEnvelopeID(itemID: first.id),
            try components.transport.finalizedEnvelopeID(itemID: second.id)
        )
        try assertWaitingForFirst()
    }

    func publishAck(
        for item: FileOutboxItem,
        receipt: DeliveryReceiptV1? = nil
    ) throws -> (url: URL, bytes: Data) {
        let envelopeID = try components().transport.finalizedEnvelopeID(itemID: item.id)
        let bytes = try DeliveryProtocolV1.sealAck(
            receipt ?? committedReceipt(payload: payload),
            context: DeliveryAckSealContext(
                envelopeID: envelopeID,
                receiverID: ackContext.receiverID,
                deviceID: ackContext.deviceID,
                connectionGeneration: ackContext.connectionGeneration,
                deviceAgreementPublicKey: ackContext.deviceAgreementPrivateKey.publicKey,
                receiverSigningPrivateKey: receiverSigning,
                receiverAgreementPrivateKey: receiverAgreement
            )
        )
        let lane = try XCTUnwrap(locator.lanes[.acks])
        let name = try MailboxLayoutV1.finalFileName(identifier: envelopeID.hexV1, kind: .acknowledgment)
        let url = lane.appendingPathComponent(name)
        try bytes.write(to: url, options: [.withoutOverwriting])
        return (url, bytes)
    }

    func publishEarlierCanonicalNoise(count: Int) throws -> [String] {
        let lane = try XCTUnwrap(locator.lanes[.acks])
        let components = try components()
        let targetIDs = try [first, second].map {
            try components.transport.finalizedEnvelopeID(itemID: $0.id).hexV1
        }
        XCTAssertEqual(targetIDs, [Data(repeating: 0x01, count: 16).hexV1, Data(repeating: 0x02, count: 16).hexV1])
        let targetNames = try targetIDs.map {
            try MailboxLayoutV1.finalFileName(identifier: $0, kind: .acknowledgment)
        }
        var names: [String] = []
        for index in 0 ..< count {
            let suffix = String(index, radix: 16)
            let identifier = String(repeating: "0", count: 32 - suffix.count) + suffix
            let name = try MailboxLayoutV1.finalFileName(identifier: identifier, kind: .acknowledgment)
            XCTAssertFalse(targetIDs.contains(identifier))
            for target in targetNames {
                XCTAssertLessThan(name, target)
            }
            XCTAssertEqual(
                try MailboxLayoutV1.classify(fileName: name, in: .acks, byteCount: 0),
                .final(kind: .acknowledgment, identifier: identifier)
            )
            let url = lane.appendingPathComponent(name)
            try Data().write(to: url, options: [.withoutOverwriting])
            XCTAssertEqual(try Data(contentsOf: url).count, 0)
            names.append(name)
        }
        XCTAssertEqual(names, names.sorted())
        XCTAssertEqual(Set(names).count, count)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: lane.path).sorted(), names)
        return names
    }

    func assertNoiseRemains(_ names: [String]) throws {
        let lane = try XCTUnwrap(locator.lanes[.acks])
        let remaining = try FileManager.default.contentsOfDirectory(atPath: lane.path)
        XCTAssertTrue(Set(names).isSubset(of: Set(remaining)))
    }

    func assertAuthenticAcknowledgment(for item: FileOutboxItem) throws {
        let components = try components()
        let envelopeID = try components.transport.finalizedEnvelopeID(itemID: item.id)
        let before = try states()
        let report = try components.scanner.scanExact(envelopeID: envelopeID)
        XCTAssertEqual(report.scannedFinalCount, 1)
        XCTAssertEqual(report.events.map(\.envelopeID), [envelopeID])
        XCTAssertEqual(report.events.map(\.classification), [.committed])
        XCTAssertTrue(report.quarantine.records.isEmpty)
        XCTAssertEqual(try states(), before)
    }

    func invalidateAcknowledgmentSignature(at url: URL) throws -> Data {
        let validBytes = try Data(contentsOf: url)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: validBytes) as? [String: Any])
        let signature = try XCTUnwrap(fields["signature"] as? String)
        XCTAssertEqual(signature.count, 86)
        let replacement = (signature.first == "A" ? "B" : "A") + String(signature.dropFirst())
        let invalidBytes = Data(String(decoding: validBytes, as: UTF8.self).replacingOccurrences(
            of: "\"signature\":\"\(signature)\"",
            with: "\"signature\":\"\(replacement)\""
        ).utf8)
        XCTAssertNotEqual(invalidBytes, validBytes)
        try invalidBytes.write(to: url)
        return invalidBytes
    }

    func encryptedLocalFiles() throws -> [URL: Data] {
        var files: [URL: Data] = [:]
        for item in [first, second] {
            let envelope = try XCTUnwrap(outbox.mailboxBinding(for: item.id))
            let url = outbox.directoryURL.appendingPathComponent(envelope.envelopeFilename)
            files[url] = try Data(contentsOf: url)
        }
        return files
    }

    func deliverForegroundOpportunities(count: Int) async throws {
        let generation = settings.receiverSettingsGenerationToken
        let ownership = try states().map(\.ownership)
        let expectedCursors = [firstCheckpoint.cursorValue, secondCheckpoint.cursorValue]
        for _ in 0 ..< count {
            if try outbox.pendingItems().isEmpty { break }
            _ = try await delivery().deliverPending()
            XCTAssertEqual(cursors.writes, Array(expectedCursors.prefix(cursors.writes.count)))
            XCTAssertEqual(settings.receiverSettingsGenerationToken, generation)
            XCTAssertEqual(try states().map(\.ownership), ownership)
            XCTAssertNil(try currentCursor(receiverBindingID: "synthetic-other-binding"))
            for lane in CoreLaneUploadProofStore.Lane.allCases {
                XCTAssertFalse(proofs.hasUploadedRecords(lane: lane, receiverBindingID: "synthetic-other-binding"))
            }
        }
    }

    func currentCursor(receiverBindingID: String? = nil) throws -> String? {
        try cursors.cursorValue(
            receiverBindingID: receiverBindingID ?? binding,
            sourceKey: firstCheckpoint.sourceKey,
            cursorKind: firstCheckpoint.cursorKind
        )
    }

    func states() throws -> [FileOutboxDeliveryStateV1] {
        try [first, second].map { try XCTUnwrap(outbox.deliveryState(for: $0.id)) }
    }

    func assertWaitingForFirst() throws {
        XCTAssertEqual(try outbox.pendingItems().map(\.id), [first.id, second.id])
        XCTAssertEqual(try outbox.pendingCursorCheckpoint(), firstCheckpoint)
        XCTAssertNil(try currentCursor())
        XCTAssertTrue(cursors.writes.isEmpty)
        XCTAssertEqual(try outbox.deliveryState(for: first.id)?.phase, .providerObserved)
        XCTAssertNotEqual(try outbox.deliveryState(for: second.id)?.phase, .committedFinalized)
        for item in [first, second] {
            XCTAssertEqual(try Data(contentsOf: item.fileURL), payload)
            let envelope = try XCTUnwrap(outbox.mailboxBinding(for: item.id))
            XCTAssertEqual(
                mailboxSHA256(try Data(contentsOf: outbox.directoryURL.appendingPathComponent(envelope.envelopeFilename))),
                envelope.envelopeSHA256
            )
        }
        for lane in CoreLaneUploadProofStore.Lane.allCases {
            XCTAssertFalse(proofs.hasUploadedRecords(lane: lane, receiverBindingID: binding))
        }
    }

    func assertCompleted() throws {
        XCTAssertTrue(try outbox.pendingItems().isEmpty)
        XCTAssertNil(try outbox.pendingCursorCheckpoint())
        XCTAssertEqual(try states().map(\.phase), [.committedFinalized, .committedFinalized])
        XCTAssertEqual(cursors.writes, [firstCheckpoint.cursorValue, secondCheckpoint.cursorValue])
        XCTAssertEqual(try currentCursor(), secondCheckpoint.cursorValue)
        XCTAssertNil(try currentCursor(receiverBindingID: "synthetic-other-binding"))
        for item in [first, second] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: item.fileURL.path))
            XCTAssertFalse(FileManager.default.fileExists(
                atPath: outbox.directoryURL.appendingPathComponent("\(item.id).hbe").path
            ))
        }
        for lane in CoreLaneUploadProofStore.Lane.allCases {
            XCTAssertTrue(proofs.hasUploadedRecords(lane: lane, receiverBindingID: binding))
            XCTAssertFalse(proofs.hasUploadedRecords(lane: lane, receiverBindingID: "synthetic-other-binding"))
        }
    }
}

private final class ReplayCursorStore: SyncCursorStoring {
    private let storage = CountingSyncCursorStore()
    var afterWrite: (() throws -> Void)?
    var rejectWrites = false
    private(set) var writes: [String] = []

    func cursorValue(receiverBindingID: String, sourceKey: String, cursorKind: String) throws -> String? {
        try storage.cursorValue(receiverBindingID: receiverBindingID, sourceKey: sourceKey, cursorKind: cursorKind)
    }

    func saveCursorValue(_ value: String, receiverBindingID: String, sourceKey: String, cursorKind: String) throws {
        if rejectWrites { throw CocoaError(.fileWriteUnknown) }
        try storage.saveCursorValue(value, receiverBindingID: receiverBindingID, sourceKey: sourceKey, cursorKind: cursorKind)
        writes.append(value)
        try afterWrite?()
    }
}

private final class ReplayTokenStore: ReceiverTokenStoring {
    private var token = ""

    func loadToken() throws -> String { token }

    func saveToken(_ token: String) throws { self.token = token }
}

private final class ReplayEnvelopeIDs {
    private var value: UInt8 = 0

    func next() -> Data {
        value += 1
        return Data(repeating: value, count: 16)
    }
}

@MainActor
final class ProductionMailboxPerformanceTests: XCTestCase {
    func testMixedFIFOCallbackVisitsAndAuthenticatedProgress() async throws {
        for count in [8, 24] {
            let manager = ReplayValidationFileManager()
            let fixture = try ForegroundReplayFixture(fileManager: manager)
            defer { fixture.removeTemporaryStores() }
            _ = try fixture.outbox.enqueueSequence(
                Array(repeating: fixture.payload, count: count - 2), receiverIdentity: fixture.binding
            )
            let cycle: [OutboxDeliveryPhase] = [.published, .providerObserved, .encrypted, .collected]
            let items = try fixture.outbox.pendingItems()
            XCTAssertEqual(items.count, count)
            for (index, item) in items.enumerated() {
                try fixture.stage(item, through: cycle[index % cycle.count])
            }
            let later = items[3]
            let lane = try XCTUnwrap(fixture.locator.lanes[.deliveries])
            let initialPublished = try FileManager.default.contentsOfDirectory(atPath: lane.path).count
            var observations: [URL: Int] = [:]
            fixture.observe = { url, _ in
                observations[url, default: 0] += 1
                return false
            }
            let delivery = try fixture.delivery()

            manager.reset()
            let background = try await delivery.publishPendingFIFOHead()
            manager.report("publishFIFOHead", size: count, observed: observations.values.sorted())
            XCTAssertEqual(Array(observations.values), [4])
            XCTAssertEqual(background.attemptedCount, 1)
            XCTAssertEqual(background.waitingCount, count)
            XCTAssertEqual(background.finalizedCount, 0)
            XCTAssertNil(try fixture.outbox.mailboxBinding(for: later.id))

            observations.removeAll()
            manager.reset()
            let foreground = try await delivery.deliverPending()
            manager.report("deliverPending", size: count, observed: observations.values.sorted())
            XCTAssertEqual(observations.values.sorted(),
                           [2, 3, 4].flatMap { Array(repeating: $0, count: count / cycle.count) })
            XCTAssertEqual(foreground.attemptedCount, count)
            XCTAssertEqual(foreground.waitingCount, count)
            XCTAssertEqual(foreground.finalizedCount, 0)
            XCTAssertEqual(try fixture.outbox.deliveryState(for: fixture.first.id)?.phase, .published)
            XCTAssertEqual(try fixture.outbox.deliveryState(for: later.id)?.phase, .published)
            XCTAssertEqual(try Data(contentsOf: later.fileURL), fixture.payload)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: lane.path).count,
                           initialPublished + count / 2)
            XCTAssertEqual(fixture.cursors.writes, [])
            XCTAssertFalse(fixture.proofs.hasUploadedRecords(lane: .steps, receiverBindingID: fixture.binding))
            print("MAILBOX_158 size=\(count) waitingHead=published later=published committed=0")

            observations.removeAll()
            fixture.observe = { url, _ in
                observations[url, default: 0] += 1
                return true
            }
            let ackDelivery = try fixture.delivery()
            manager.reset()
            let unsigned = try await ackDelivery.reconcilePendingFIFOHeadAcknowledgment(
                afterAcknowledgmentCheckpoint: nil
            )
            manager.report("reconcileFIFOHeadAcknowledgment/noAck", size: count, observed: observations.values.sorted())
            XCTAssertEqual(unsigned.finalizedCount, 0)
            XCTAssertEqual(Array(observations.values), [1])
            XCTAssertEqual(try fixture.outbox.deliveryState(for: fixture.first.id)?.phase, .providerObserved)
            XCTAssertEqual(fixture.cursors.writes, [])

            let receipt = try fixture.publishAck(for: fixture.first)
            observations.removeAll()
            manager.reset()
            let signed = try await ackDelivery.reconcilePendingFIFOHeadAcknowledgment(
                afterAcknowledgmentCheckpoint: nil
            )
            manager.report("reconcileFIFOHeadAcknowledgment/signed", size: count, observed: observations.values.sorted())
            XCTAssertEqual(signed.finalizedCount, 1)
            XCTAssertTrue(observations.isEmpty)
            XCTAssertEqual(signed.waitingCount, count - 1)
            XCTAssertEqual(try fixture.outbox.deliveryState(for: fixture.first.id)?.phase, .committedFinalized)
            XCTAssertEqual(try fixture.outbox.deliveryState(for: later.id)?.phase, .published)
            // The exact-name background scan deliberately leaves the provider ACK.
            XCTAssertEqual(try Data(contentsOf: receipt.url), receipt.bytes)
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.first.fileURL.path))
            XCTAssertEqual(signed.ackCleanupFailureCount, 0)
            XCTAssertEqual(fixture.cursors.writes, [fixture.firstCheckpoint.cursorValue])
            XCTAssertTrue(fixture.proofs.hasUploadedRecords(lane: .steps, receiverBindingID: fixture.binding))
            XCTAssertFalse(fixture.proofs.hasUploadedRecords(lane: .workouts, receiverBindingID: fixture.binding))
            print("MAILBOX_158 size=\(count) authenticatedHead=committedFinalized later=published committed=1")
        }
    }

    func testPublishedRoutingRejectsStaleOwnershipBeforeObservation() async throws {
        let fixture = try ForegroundReplayFixture()
        defer { fixture.removeTemporaryStores() }
        try fixture.stage(fixture.first, through: .published)
        let before = try fixture.outbox.pendingItems()
        try fixture.settings.invalidateReceiverSettingsGeneration()
        var observations = 0
        fixture.observe = { _, _ in observations += 1; return true }

        do {
            _ = try await fixture.delivery().publishPendingFIFOHeadWithOwnership()
            XCTFail("Stale ownership must reject before observation")
        } catch let error as ProductionMailboxItemDeliveryError {
            XCTAssertEqual(error.phase, .initialAdvance)
            XCTAssertEqual(error.itemID, fixture.first.id)
        }
        do {
            _ = try await fixture.delivery().reconcilePendingFIFOHeadAcknowledgment(afterAcknowledgmentCheckpoint: nil)
            XCTFail("Public reconciliation must reject stale ownership")
        } catch let phase as ProductionMailboxDeliveryPhaseError {
            XCTAssertEqual(phase, .initialAdvance)
        }
        XCTAssertEqual(observations, 0)
        XCTAssertEqual(try fixture.outbox.pendingItems(), before)
        XCTAssertEqual(fixture.cursors.writes, [])
    }

    func testPublishedObservationCASRejectsReentrantStateChange() async throws {
        let fixture = try ForegroundReplayFixture()
        defer { fixture.removeTemporaryStores() }
        try fixture.stage(fixture.first, through: .published)
        let expected = try XCTUnwrap(fixture.outbox.deliveryState(for: fixture.first.id))
        let ownership = try XCTUnwrap(expected.ownership)
        let competing = FileOutboxDeliveryStateV1.retryable(
            from: .published, ownership: ownership, code: .observationRetry
        )
        var observations = 0
        fixture.observe = { _, _ in
            observations += 1
            _ = try fixture.outbox.compareAndSetDeliveryState(
                itemID: fixture.first.id, expected: expected, updated: competing
            )
            return true
        }
        do {
            _ = try await fixture.delivery().publishPendingFIFOHeadWithOwnership()
            XCTFail("Observation must not replace a competing state write")
        } catch let error as ProductionMailboxItemDeliveryError {
            XCTAssertEqual(error.phase, .initialAdvance)
            XCTAssertEqual(error.itemID, fixture.first.id)
        }
        XCTAssertEqual(observations, 1)
        XCTAssertEqual(try fixture.outbox.deliveryState(for: fixture.first.id), competing)
        XCTAssertEqual(fixture.cursors.writes, [])
    }
}

private final class PayloadPublicationFault: FileManager {
    enum CollisionTiming { case beforeFinalCheck, duringMove }

    var collisionTiming: CollisionTiming?
    private(set) var interruptedID: String?

    override func fileExists(atPath path: String) -> Bool {
        let destination = URL(fileURLWithPath: path)
        if collisionTiming == .beforeFinalCheck, destination.pathExtension == "json",
           !super.fileExists(atPath: path) {
            let staged = destination.deletingPathExtension().appendingPathExtension("staged")
            if super.fileExists(atPath: staged.path) {
                collisionTiming = nil
                try? createDirectory(at: destination, withIntermediateDirectories: false)
                interruptedID = destination.deletingPathExtension().lastPathComponent
                return true
            }
        }
        return super.fileExists(atPath: path)
    }

    override func moveItem(at srcURL: URL, to dstURL: URL) throws {
        if collisionTiming == .duringMove && srcURL.pathExtension == "staged" && dstURL.pathExtension == "json" {
            collisionTiming = nil
            try createDirectory(at: dstURL, withIntermediateDirectories: false)
            interruptedID = dstURL.deletingPathExtension().lastPathComponent
            try super.moveItem(at: srcURL, to: dstURL)
            return
        }
        try super.moveItem(at: srcURL, to: dstURL)
    }
}

private final class ProjectionJournalUnlinkFault: FileManager {
    var failUnlink = false
    private(set) var attemptedUnlink = false

    override func removeItem(at url: URL) throws {
        if failUnlink && url.lastPathComponent == ".enqueue-transaction" {
            attemptedUnlink = true
            throw CocoaError(.fileWriteUnknown)
        }
        try super.removeItem(at: url)
    }
}

// These are artifact visits through the same FileManager call sites used by
// FileOutbox: directory results, payload metadata, and envelope hardening.
// Enumeration and validation dimensions overlap and must not be added together.
private final class ReplayValidationFileManager: FileManager {
    private var payloadEntries = 0
    private var envelopeEntries = 0
    private var payloadAttributes = 0
    private var envelopeHardening = 0

    func reset() {
        payloadEntries = 0
        envelopeEntries = 0
        payloadAttributes = 0
        envelopeHardening = 0
    }

    func outboxEntryCounts() -> (payload: Int, envelope: Int) {
        (payloadEntries, envelopeEntries)
    }

    func report(_ callback: String, size: Int, observed: [Int] = []) {
        XCTAssertGreaterThan(payloadAttributes, 0)
        XCTAssertGreaterThan(envelopeHardening, 0)
        print("MAILBOX_158 size=\(size) callback=\(callback) payloadEntries=\(payloadEntries) "
              + "envelopeEntries=\(envelopeEntries) payloadAttributes=\(payloadAttributes) "
              + "envelopeHardening=\(envelopeHardening) observations=\(observed)")
    }

    override func contentsOfDirectory(
        at url: URL, includingPropertiesForKeys keys: [URLResourceKey]?,
        options mask: FileManager.DirectoryEnumerationOptions = []
    ) throws -> [URL] {
        let entries = try super.contentsOfDirectory(at: url, includingPropertiesForKeys: keys, options: mask)
        if url.lastPathComponent == "outbox" {
            for entry in entries {
                if entry.pathExtension == "json" { payloadEntries += 1 }
                if entry.pathExtension == "hbe" { envelopeEntries += 1 }
            }
        }
        return entries
    }

    override func attributesOfItem(atPath path: String) throws -> [FileAttributeKey: Any] {
        if URL(fileURLWithPath: path).pathExtension == "json" { payloadAttributes += 1 }
        return try super.attributesOfItem(atPath: path)
    }

    override func setAttributes(_ attributes: [FileAttributeKey: Any], ofItemAtPath path: String) throws {
        if URL(fileURLWithPath: path).pathExtension == "hbe",
           (attributes[.posixPermissions] as? NSNumber)?.intValue == 0o400 {
            envelopeHardening += 1
        }
        try super.setAttributes(attributes, ofItemAtPath: path)
    }
}
#endif
