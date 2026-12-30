import BackgroundTasks
import Combine
import CryptoKit
import Darwin
import Foundation
import HealthKit
import os
import UIKit
import XCTest
@testable import HealthBridgeCompanion

@MainActor
final class MailboxForegroundLaunchCatchUpTests: XCTestCase {
    #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
    func testFreshURLFreeNativePairingEnablesAutomaticSyncAndPublishesFirstPayloadWithAuthenticatedACK() async throws {
        let fixture = try MailboxLaunchFixture(representation: .raw, enabled: false, unpaired: true)
        let pending = MemoryReceiverTokenStore()
        let state = ReceiverPairingStateStore(
            pendingStore: pending, installationIDStore: MemoryReceiverTokenStore(),
            cancellationStore: MemoryReceiverTokenStore(),
            installationIDGenerator: { "00000000-0000-4000-8000-000000000077" },
            deviceCredentialGenerator: { "hb_" + String(repeating: "a", count: 64) }
        )
        let peer = try ExchangePeer()
        let privateRoot = fixture.root.appendingPathComponent("first-native-exchange")
        var requests: [Data] = []
        var completionReads = 0
        func requirePrivateURL(_ url: URL) throws {
            guard url.isFileURL,
                  url.standardizedFileURL.path.hasPrefix(privateRoot.standardizedFileURL.path + "/") else {
                XCTFail("Native exchange escaped the private fixture root")
                throw ExchangeFailure.invalidPeer
            }
        }
        let io = NativeMailboxPairingIO(resolve: { descriptor in
            XCTAssertEqual(descriptor, try peer.invitation().mailboxBootstrap)
            let directory = privateRoot.appendingPathComponent("pairing/\(descriptor.invitationID)")
            try requirePrivateURL(directory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            return directory
        }, publish: { url, bytes in
            try requirePrivateURL(url)
            guard url.lastPathComponent == "request.hbp" else { throw ExchangeFailure.invalidPeer }
            let staged = try XCTUnwrap(state.loadPending())
            let object = try XCTUnwrap(JSONSerialization.jsonObject(
                with: Data(try pending.loadToken().utf8)) as? [String: Any])
            let sealed = try XCTUnwrap(object["sealedRequest"] as? String)
            XCTAssertEqual(Data(base64Encoded: sealed), bytes, "Persist the exact request before publication")
            requests.append(bytes)
            try ExchangePeer.write(bytes, to: url)
            try ExchangePeer.write(peer.completion(request: bytes, pending: staged),
                to: url.deletingLastPathComponent().appendingPathComponent("completion.hbp"))
        }, read: { url in
            try requirePrivateURL(url)
            if url.lastPathComponent == "completion.hbp" { completionReads += 1 }
            return FileManager.default.fileExists(atPath: url.path) ? .available(try Data(contentsOf: url)) : .missing
        }, hydrate: { url in
            try requirePrivateURL(url)
        }, wait: { throw ExchangeFailure.responseUnavailable })
        let keysBefore = try fixture.keys.loadOrCreate()
        let freshAnchor = try HealthKitAnchorCursorCodec.encode(HKQueryAnchor(fromValue: 43))
        let freshSampleID = UUID()
        var rawBindings: [String] = []
        var rawAnchors: [String?] = []
        let runtime = try fixture.makeRuntime(
            cleanup: nil, nativeMailboxIO: io, pairingStateStore: state,
            firstReaderOverride: { anchor, _, now in
                let record = try XCTUnwrap(fixture.settings.currentConnectionRecordV2())
                guard case .available(let identity) = record.mailboxIdentity else {
                    throw ExchangeFailure.invalidPeer
                }
                XCTAssertEqual(identity.opaqueBinding, peer.expectedBinding)
                XCTAssertEqual(record.localScope.bindingID, identity.opaqueBinding)
                XCTAssertNil(try fixture.cursors.cursorValue(
                    receiverBindingID: identity.opaqueBinding,
                    sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey,
                    cursorKind: StepCountSyncBatchFactory.anchoredCursorKind
                ))
                rawBindings.append(identity.opaqueBinding)
                rawAnchors.append(anchor)
                fixture.reads.append("raw")
                if anchor == fixture.nextAnchor {
                    // New data is ready before the second opportunity, even though its
                    // first turn belongs to the previously acknowledged raw checkpoint.
                    let start = Calendar.current.startOfDay(for: now)
                    return HealthKitAnchoredStepChanges(
                        stepSamples: [HealthKitStepSampleSummary(
                            uuid: freshSampleID, start: start, end: now, count: 29
                        )],
                        deletedStepSamples: [], anchorCursorValue: freshAnchor,
                        windowStart: start, windowEnd: now
                    )
                }
                XCTAssertNil(anchor, "The initial raw payload must not be replayed from a different anchor.")
                return fixture.rawChanges(now: now, hasRecords: true)
            },
            deliveryOverride: { try fixture.nativeFlowDelivery(peer: peer) },
            authorizationOverride: { _ in
                XCTFail("Automatic work must not request HealthKit authorization")
                throw ExchangeFailure.invalidPeer
            }
        )
        addTeardownBlock { @MainActor in
            fixture.readSuspension?.release()
            await runtime.viewModel.waitForAutomaticSyncPreferenceWorkForTesting()
            runtime.viewModel.requestBackgroundSyncEnabled(false)
            await runtime.viewModel.waitForAutomaticSyncDisableCleanup()
            await fixture.join(runtime)
            runtime.automaticSyncRuntime.stopAdmission()
            await runtime.automaticSyncRuntime.cancelAndWait()
            await fixture.join(runtime)
            XCTAssertEqual(fixture.ownersStarted, fixture.ownersFinished)
            fixture.removeOwnedStores()
        }
        await runtime.bootstrap()
        await fixture.join(runtime)
        XCTAssertNil(try fixture.settings.currentConnectionRecordV2())
        XCTAssertNil(fixture.settings.receiverBindingID)
        XCTAssertTrue(try fixture.settings.receiverSettingsAreCleared(),
            "An unpaired URL display default is not a committed HTTP connection")
        XCTAssertTrue(try fixture.settings.loadBearerToken().isEmpty)
        XCTAssertEqual(try fixture.keys.publicSummary().state, .active)
        XCTAssertTrue(runtime.viewModel.healthPermissionsRequested)
        XCTAssertFalse(runtime.viewModel.hasPendingPrivateStorageRecovery)
        XCTAssertFalse(runtime.viewModel.hasTransientPrivateStorageFailure)
        XCTAssertFalse(fixture.outbox.destructiveRecoveryIsRequested)
        XCTAssertFalse(runtime.viewModel.backgroundSyncRequestedEnabled)
        XCTAssertFalse(runtime.viewModel.backgroundSyncEnabled)
        XCTAssertFalse(runtime.viewModel.automaticSyncToggleIsOn)
        XCTAssertFalse(fixture.background.isEnabled)
        XCTAssertTrue(fixture.reads.isEmpty)
        XCTAssertTrue(try fixture.outbox.pendingItems().isEmpty)
        let generationBeforeImport = fixture.settings.receiverSettingsGenerationToken
        let invitation = try JSONEncoder().encode(peer.invitation())
        let link = try XCTUnwrap(URL(string: "healthbridge://pair?payload=\(ExchangePeer.b64(invitation))"))

        await runtime.viewModel.importPairingURL(link)

        XCTAssertEqual(requests.count, 1)
        XCTAssertGreaterThan(completionReads, 0)
        XCTAssertNil(try state.loadPending())
        let committed = try XCTUnwrap(fixture.settings.currentConnectionRecordV2())
        guard case .available(let identity) = committed.mailboxIdentity else {
            XCTFail("Fresh native enrollment must commit its authenticated identity")
            throw ExchangeFailure.invalidPeer
        }
        let generation = fixture.settings.receiverSettingsGenerationToken
        XCTAssertNotEqual(generation, generationBeforeImport)
        XCTAssertEqual(committed.activation, .paired(activeTransport: .mailbox))
        XCTAssertEqual(committed.localScope.bindingID, identity.opaqueBinding)
        XCTAssertEqual(fixture.settings.receiverBindingID, identity.opaqueBinding)
        XCTAssertEqual(identity.opaqueBinding, peer.expectedBinding)
        XCTAssertEqual(identity.deviceSigningKeyID, keysBefore.signingKeyID)
        XCTAssertEqual(identity.deviceAgreementKeyID, keysBefore.agreementKeyID)
        XCTAssertEqual(identity.receiverSigningPublicKey, ExchangePeer.b64(peer.signing.publicKey.rawRepresentation))
        XCTAssertEqual(identity.receiverAgreementPublicKey, ExchangePeer.b64(peer.agreement.publicKey.rawRepresentation))
        XCTAssertEqual(runtime.viewModel.setupState, .ready)
        XCTAssertTrue(runtime.viewModel.receiverSettingsSaved)
        XCTAssertFalse(runtime.viewModel.statusIsError)
        XCTAssertFalse(runtime.viewModel.canSaveReceiverSettings)
        XCTAssertTrue(runtime.viewModel.canSendConnectionTest)
        XCTAssertTrue(runtime.viewModel.canChangeAutomaticSyncSetting)
        XCTAssertTrue(runtime.viewModel.healthPermissionsRequested)
        XCTAssertFalse(runtime.viewModel.hasPendingPrivateStorageRecovery)
        XCTAssertFalse(runtime.viewModel.hasTransientPrivateStorageFailure)
        XCTAssertTrue(runtime.viewModel.receiverURLString.isEmpty)
        XCTAssertTrue(runtime.viewModel.bearerToken.isEmpty)
        XCTAssertTrue(fixture.settings.receiverURLString.isEmpty)
        XCTAssertTrue(try fixture.settings.loadBearerToken().isEmpty)
        XCTAssertFalse(fixture.background.isEnabled)
        XCTAssertFalse(runtime.viewModel.backgroundSyncRequestedEnabled)
        XCTAssertFalse(runtime.viewModel.backgroundSyncEnabled)
        XCTAssertFalse(runtime.viewModel.automaticSyncToggleIsOn)
        XCTAssertTrue(fixture.reads.isEmpty)
        XCTAssertTrue(try fixture.outbox.pendingItems().isEmpty)
        XCTAssertEqual(try fixture.keys.loadOrCreate(), keysBefore)
        XCTAssertEqual(runtime.viewModel.automaticSyncSelectedEligibleTypeCodes(), ["steps"])
        XCTAssertNil(try fixture.cursors.cursorValue(
            receiverBindingID: identity.opaqueBinding,
            sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey,
            cursorKind: StepCountSyncBatchFactory.anchoredCursorKind
        ))

        runtime.viewModel.requestBackgroundSyncEnabled(true)
        await runtime.viewModel.waitForAutomaticSyncPreferenceWorkForTesting()
        await fixture.join(runtime)

        XCTAssertTrue(runtime.viewModel.backgroundSyncRequestedEnabled,
            "The committed native connection must permit automatic enable without HTTP settings")
        XCTAssertTrue(runtime.viewModel.backgroundSyncEnabled)
        XCTAssertTrue(runtime.viewModel.automaticSyncToggleIsOn)
        XCTAssertTrue(fixture.background.isEnabled)
        XCTAssertFalse(runtime.viewModel.statusIsError, runtime.viewModel.statusMessage)
        XCTAssertEqual(try fixture.settings.currentConnectionRecordV2(), committed)
        XCTAssertEqual(fixture.settings.receiverSettingsGenerationToken, generation)
        XCTAssertEqual(try fixture.keys.loadOrCreate(), keysBefore)
        XCTAssertTrue(runtime.viewModel.receiverURLString.isEmpty)
        XCTAssertTrue(runtime.viewModel.bearerToken.isEmpty)
        XCTAssertTrue(fixture.settings.receiverURLString.isEmpty)
        XCTAssertTrue(try fixture.settings.loadBearerToken().isEmpty)
        // Fail boundedly at the completed enable decision; never wait for a success signal.
        _ = try XCTUnwrap(fixture.background.isEnabled ? true : nil,
            "NOT_REACHED: encrypted first payload and ACK until enable succeeds")
        XCTAssertEqual(rawBindings, [identity.opaqueBinding], "One first read on the authenticated new binding")
        XCTAssertEqual(rawAnchors, [nil], "The first raw read starts without a shared or automatic anchor")
        XCTAssertGreaterThan(fixture.deliveryConstructions, 0)
        let beforeACK = try fixture.outbox.pendingItems()
        let item = try XCTUnwrap(beforeACK.first, "The real automatic owner must enqueue its first payload")
        XCTAssertEqual(item.receiverIdentity, identity.opaqueBinding)
        XCTAssertEqual(item.deliveryState?.phase, .providerObserved)
        let components = try fixture.nativeFlowComponents(peer: peer)
        let locator = try components.locate()
        let envelopeID = try components.transport.finalizedEnvelopeID(itemID: item.id)
        let envelopeName = try MailboxLayoutV1.finalFileName(identifier: envelopeID.hexV1, kind: .delivery)
        let envelopeURL = try XCTUnwrap(locator.lanes[.deliveries]).appendingPathComponent(envelopeName)
        let envelope = try Data(contentsOf: envelopeURL)
        let opened = try DeliveryProtocolV1.openDelivery(envelope, context: DeliveryEnvelopeOpenContext(
            receiverID: components.ackContext.receiverID, deviceID: components.ackContext.deviceID,
            connectionGeneration: Int64(identity.connectionGeneration),
            receiverAgreementPrivateKey: peer.agreement,
            senderSigningPublicKey: components.deviceSigningPublicKey
        ))
        let payload = try Data(contentsOf: item.fileURL)
        XCTAssertEqual(opened.plaintext, payload)
        XCTAssertEqual(opened.payloadSHA256, ExchangePeer.hex(ExchangePeer.hash(payload)))
        let batch = try JSONDecoder().decode(HealthBridgeBatchV1.self, from: opened.plaintext)
        XCTAssertEqual(batch.samples.map(\.typeCode), ["steps"])
        XCTAssertEqual(batch.samples.first?.metadata["sample_kind"], "raw_quantity")
        XCTAssertEqual(batch.samples.first?.value, 17)
        XCTAssertEqual(batch.sync.cursors.first {
            $0.cursorKind == StepCountSyncBatchFactory.anchoredCursorKind
        }?.cursorValue, fixture.nextAnchor)
        XCTAssertNil(try fixture.cursors.cursorValue(
            receiverBindingID: identity.opaqueBinding,
            sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey,
            cursorKind: StepCountSyncBatchFactory.anchoredCursorKind
        ), "Publication alone must not advance the raw cursor")
        let noACK = try await fixture.nativeFlowDelivery(peer: peer)
            .reconcilePendingFIFOHeadAcknowledgment(afterAcknowledgmentCheckpoint: nil)
        XCTAssertEqual(noACK.finalizedCount, 0)
        XCTAssertEqual(try fixture.outbox.pendingItems(), beforeACK)
        XCTAssertNil(try fixture.cursors.cursorValue(
            receiverBindingID: identity.opaqueBinding,
            sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey,
            cursorKind: StepCountSyncBatchFactory.anchoredCursorKind
        ))
        let pendingSteps = try fixture.pending()
        XCTAssertNotNil(pendingSteps["steps"])
        await runtime.automaticSyncRuntime.runAutomaticSync(reason: .scheduledRefresh)
        await fixture.join(runtime)
        XCTAssertEqual(fixture.reads, ["raw"], "An unacknowledged raw head must block further collection")
        XCTAssertEqual(try fixture.outbox.pendingItems(), beforeACK)
        XCTAssertEqual(try fixture.pending(), pendingSteps)

        let unrelatedBytes = try beforeACK.dropFirst().map { try Data(contentsOf: $0.fileURL) }
        func sealACK(envelopeID: Data, payloadSHA256: String, receiptID: Int64) throws -> Data {
            try DeliveryProtocolV1.sealAck(
                DeliveryReceiptV1(
                    result: .committed, payloadSHA256: payloadSHA256,
                    receiptID: receiptID, datasetGeneration: 1,
                    committedAtMS: Int64(Date().timeIntervalSince1970 * 1_000), errorCode: nil
                ),
                context: DeliveryAckSealContext(
                    envelopeID: envelopeID, receiverID: components.ackContext.receiverID,
                    deviceID: components.ackContext.deviceID,
                    connectionGeneration: Int64(identity.connectionGeneration),
                    deviceAgreementPublicKey: try fixture.keys.agreementPrivateKey().publicKey,
                    receiverSigningPrivateKey: peer.signing, receiverAgreementPrivateKey: peer.agreement
                )
            )
        }
        let ack = try sealACK(envelopeID: envelopeID, payloadSHA256: opened.payloadSHA256, receiptID: 1)
        let ackName = try MailboxLayoutV1.finalFileName(identifier: envelopeID.hexV1, kind: .acknowledgment)
        let ackURL = try XCTUnwrap(locator.lanes[.acks]).appendingPathComponent(ackName)
        try ack.write(to: ackURL, options: [.withoutOverwriting])
        let accepted = try await fixture.nativeFlowDelivery(peer: peer)
            .reconcilePendingFIFOHeadAcknowledgment(afterAcknowledgmentCheckpoint: nil)
        XCTAssertEqual(accepted.finalizedCount, 1)
        XCTAssertEqual(accepted.hydration.requestedDownloadCount, 0)
        XCTAssertNil(try fixture.outbox.pendingItem(id: item.id))
        XCTAssertEqual(try fixture.outbox.pendingItems(), Array(beforeACK.dropFirst()),
            "An authenticated ACK retires only its FIFO item, not unrelated daily/cursor work")
        XCTAssertEqual(try beforeACK.dropFirst().map { try Data(contentsOf: $0.fileURL) }, unrelatedBytes)
        XCTAssertNil(try fixture.cursors.cursorValue(
            receiverBindingID: identity.opaqueBinding,
            sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey,
            cursorKind: StepCountSyncBatchFactory.anchoredCursorKind
        ), "Cursorless automatic fallback must not initialize shared progress, even after committed ACK")
        XCTAssertEqual(try fixture.settings.currentConnectionRecordV2(), committed)
        XCTAssertEqual(fixture.settings.receiverSettingsGenerationToken, generation)
        XCTAssertEqual(try fixture.keys.loadOrCreate(), keysBefore)
        XCTAssertFalse(runtime.viewModel.canSaveReceiverSettings)
        XCTAssertTrue(runtime.viewModel.receiverURLString.isEmpty)
        XCTAssertTrue(runtime.viewModel.bearerToken.isEmpty)
        XCTAssertTrue(fixture.background.isEnabled)
        XCTAssertEqual(try fixture.pending(), pendingSteps, "Raw ACK must leave daily Steps work pending")
        let automaticAnchorKind = GenericQuantitySyncBatchFactory.automaticAnchoredCursorKind(for: "steps")
        func automaticAnchor() throws -> String? {
            try fixture.cursors.cursorValue(
                receiverBindingID: identity.opaqueBinding, sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey,
                cursorKind: automaticAnchorKind
            )
        }
        XCTAssertEqual(try automaticAnchor(), fixture.nextAnchor)

        fixture.offerData = true
        await runtime.automaticSyncRuntime.runAutomaticSync(reason: .scheduledRefresh)
        await fixture.join(runtime)
        XCTAssertEqual(fixture.reads, ["raw", "daily"],
            "Acknowledged raw coverage must get a daily turn even when fresh raw is available")
        let nextItems = try fixture.outbox.pendingItems()
        XCTAssertEqual(nextItems.count, 1)
        let nextItem = try XCTUnwrap(nextItems.first)
        XCTAssertEqual(nextItem.deliveryState?.phase, .providerObserved)
        let nextPayload = try Data(contentsOf: nextItem.fileURL)
        let nextBatch = try JSONDecoder().decode(HealthBridgeBatchV1.self, from: nextPayload)
        XCTAssertFalse(nextBatch.samples.isEmpty)
        XCTAssertTrue(nextBatch.samples.allSatisfy {
            $0.metadata["sample_kind"] == "daily_aggregate" && $0.metadata["aggregation_completeness"] == "complete"
        })
        XCTAssertEqual(try fixture.pending(), pendingSteps, "Publication must not retire the pending Steps generation")

        await runtime.automaticSyncRuntime.runAutomaticSync(reason: .scheduledRefresh)
        await fixture.join(runtime)
        XCTAssertEqual(fixture.reads, ["raw", "daily"], "A held daily head must also block fresh raw collection")
        XCTAssertEqual(try fixture.outbox.pendingItems().map(\.id), [nextItem.id])
        XCTAssertEqual(try Data(contentsOf: nextItem.fileURL), nextPayload)
        XCTAssertEqual(try automaticAnchor(), fixture.nextAnchor)

        let dailyEnvelopeID = try components.transport.finalizedEnvelopeID(itemID: nextItem.id)
        let dailyACK = try sealACK(
            envelopeID: dailyEnvelopeID, payloadSHA256: ExchangePeer.hex(ExchangePeer.hash(nextPayload)), receiptID: 2
        )
        let dailyACKName = try MailboxLayoutV1.finalFileName(identifier: dailyEnvelopeID.hexV1, kind: .acknowledgment)
        try dailyACK.write(to: ackURL.deletingLastPathComponent().appendingPathComponent(dailyACKName),
            options: [.withoutOverwriting])
        let dailyAccepted = try await fixture.nativeFlowDelivery(peer: peer)
            .reconcilePendingFIFOHeadAcknowledgment(afterAcknowledgmentCheckpoint: nil)
        XCTAssertEqual(dailyAccepted.finalizedCount, 1)
        XCTAssertTrue(try fixture.outbox.pendingItems().isEmpty)
        XCTAssertEqual(try fixture.pending(), pendingSteps, "This daily turn cannot retire unread raw work")

        await runtime.automaticSyncRuntime.runAutomaticSync(reason: .scheduledRefresh)
        await fixture.join(runtime)
        XCTAssertEqual(fixture.reads, ["raw", "daily", "raw"])
        XCTAssertEqual(rawAnchors, [nil, fixture.nextAnchor], "Fresh raw resumes from the exact ACK's checkpoint")
        let freshItems = try fixture.outbox.pendingItems()
        XCTAssertEqual(freshItems.count, 1)
        let freshItem = try XCTUnwrap(freshItems.first)
        XCTAssertEqual(freshItem.deliveryState?.phase, .providerObserved)
        let freshBatch = try JSONDecoder().decode(HealthBridgeBatchV1.self, from: Data(contentsOf: freshItem.fileURL))
        XCTAssertEqual(freshBatch.samples.map(\.value), [29])
        XCTAssertEqual(freshBatch.samples.map { $0.metadata["sample_kind"] }, ["raw_quantity"])
        XCTAssertEqual(try automaticAnchor(), fixture.nextAnchor, "Publishing new raw cannot advance its checkpoint")
        XCTAssertNil(try fixture.cursors.cursorValue(
            receiverBindingID: identity.opaqueBinding, sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey,
            cursorKind: StepCountSyncBatchFactory.anchoredCursorKind
        ))
        XCTAssertFalse(fixture.proofs.hasUploadedRecords(lane: .steps, receiverBindingID: identity.opaqueBinding))

        #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        // Only this isolated synthetic fixture's already-observed wire and keys.
        let witness: [String: Any] = [
            "schema_version": 1,
            "envelope_b64": envelope.base64EncodedString(),
            "ack_b64": ack.base64EncodedString(),
            "plaintext_b64": opened.plaintext.base64EncodedString(),
            "receiver_id_hex": identity.receiverID,
            "device_id_hex": identity.deviceID,
            "connection_generation": identity.connectionGeneration,
            "receiver_agreement_private_key_b64": peer.agreement.rawRepresentation.base64EncodedString(),
            "receiver_signing_private_key_b64": peer.signing.rawRepresentation.base64EncodedString(),
            "device_signing_public_key_b64": components.deviceSigningPublicKey.rawRepresentation.base64EncodedString(),
            "device_agreement_private_key_b64": try fixture.keys.agreementPrivateKey().rawRepresentation.base64EncodedString(),
            "payload_sha256": opened.payloadSHA256,
        ]
        let witnessData = try JSONSerialization.data(withJSONObject: witness, options: [.sortedKeys])
        print("HERMES_SYNTHETIC_NATIVE_INTEROP_V1 " + String(decoding: witnessData, as: UTF8.self))
        #endif
    }
    #endif

    func testFreshNativePairingUsesComposedOwnerWithoutHTTPOrAutomaticSync() async throws {
        #if !HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        throw XCTSkip("Build the App host and test target with HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST.")
        #else
        let fixture = try MailboxLaunchFixture(representation: .raw, enabled: false, unpaired: true)
        XCTAssertNil(try fixture.settings.currentConnectionRecordV2())
        let pending = MemoryReceiverTokenStore()
        let state = ReceiverPairingStateStore(
            pendingStore: pending, installationIDStore: MemoryReceiverTokenStore(),
            cancellationStore: MemoryReceiverTokenStore(),
            installationIDGenerator: { "00000000-0000-4000-8000-000000000077" },
            deviceCredentialGenerator: { "hb_" + String(repeating: "a", count: 64) }
        )
        let peer = try ExchangePeer()
        let privateRoot = fixture.root.appendingPathComponent("native-exchange")
        var publishedRequests: [Data] = []
        var responseReads = 0
        let io = NativeMailboxPairingIO(resolve: { descriptor in
            XCTAssertEqual(descriptor, try peer.invitation().mailboxBootstrap)
            let directory = privateRoot.appendingPathComponent("pairing/\(descriptor.invitationID)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            return directory
        }, publish: { url, bytes in
            guard url.isFileURL, url.standardizedFileURL.path.hasPrefix(privateRoot.standardizedFileURL.path + "/") else {
                XCTFail("Operation escaped private fixture root")
                throw ExchangeFailure.invalidPeer
            }
            guard url.lastPathComponent == "request.hbp" else { throw ExchangeFailure.invalidPeer }
            let staged = try XCTUnwrap(state.loadPending())
            let encoded = try pending.loadToken()
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(encoded.utf8)) as? [String: Any])
            let sealed = try XCTUnwrap(object["sealedRequest"] as? String)
            XCTAssertEqual(Data(base64Encoded: sealed), bytes, "Persist request before publishing")
            publishedRequests.append(bytes)
            try ExchangePeer.write(bytes, to: url)
            try ExchangePeer.write(peer.completion(request: bytes, pending: staged),
                to: url.deletingLastPathComponent().appendingPathComponent("completion.hbp"))
        }, read: { url in
            guard url.isFileURL, url.standardizedFileURL.path.hasPrefix(privateRoot.standardizedFileURL.path + "/") else {
                XCTFail("Operation escaped private fixture root")
                throw ExchangeFailure.invalidPeer
            }
            if url.lastPathComponent == "completion.hbp" { responseReads += 1 }
            return FileManager.default.fileExists(atPath: url.path) ? .available(try Data(contentsOf: url)) : .missing
        }, hydrate: { url in
            guard url.isFileURL, url.standardizedFileURL.path.hasPrefix(privateRoot.standardizedFileURL.path + "/") else {
                XCTFail("Operation escaped private fixture root")
                throw ExchangeFailure.invalidPeer
            }
        }, wait: { throw ExchangeFailure.responseUnavailable })
        let runtime = try fixture.makeRuntime(cleanup: nil, nativeMailboxIO: io, pairingStateStore: state)
        addTeardownBlock { @MainActor in
            fixture.readSuspension?.release()
            await runtime.viewModel.waitForAutomaticSyncDisableCleanup()
            await fixture.join(runtime)
            runtime.automaticSyncRuntime.stopAdmission()
            await runtime.automaticSyncRuntime.cancelAndWait()
            await fixture.join(runtime)
            XCTAssertEqual(fixture.ownersStarted, fixture.ownersFinished)
            fixture.removeOwnedStores()
        }
        let keysBefore = try fixture.keys.loadOrCreate()
        await runtime.bootstrap()
        let generationBeforeImport = fixture.settings.receiverSettingsGenerationToken
        XCTAssertNil(fixture.settings.receiverBindingID)
        XCTAssertEqual(try fixture.cursors.cursorValue(
            receiverBindingID: fixture.identity.opaqueBinding,
            sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey,
            cursorKind: StepCountSyncBatchFactory.anchoredCursorKind
        ), fixture.previousAnchor)
        XCTAssertEqual(try fixture.cursors.cursorValue(
            receiverBindingID: fixture.identity.opaqueBinding,
            sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey,
            cursorKind: DailyActivityAggregateSyncPolicy.cursorKind
        ), fixture.previousDailyCursor)
        let invitation = try JSONEncoder().encode(peer.invitation())
        let link = try XCTUnwrap(URL(string: "healthbridge://pair?payload=\(ExchangePeer.b64(invitation))"))
        await runtime.viewModel.importPairingURL(link)
        XCTAssertEqual(runtime.viewModel.setupState, .ready, "Fresh native pairing must publish ready immediately without reload or relaunch")
        XCTAssertFalse(runtime.viewModel.statusIsError, "Successful native pairing must not leave an error presentation")
        XCTAssertEqual(publishedRequests.count, 1, "NOT_REACHED: native request publication")
        XCTAssertGreaterThan(responseReads, 0, "NOT_REACHED: authenticated response")
        let record = try XCTUnwrap(fixture.settings.currentConnectionRecordV2())
        XCTAssertEqual(record.activation, .paired(activeTransport: .mailbox))
        guard case .available(let identity) = record.mailboxIdentity else { return XCTFail("No native commit") }
        XCTAssertEqual(identity.opaqueBinding, peer.expectedBinding)
        XCTAssertTrue(fixture.settings.receiverURLString.isEmpty)
        XCTAssertTrue(try fixture.settings.loadBearerToken().isEmpty)
        XCTAssertNil(try state.loadPending())
        XCTAssertFalse(fixture.background.isEnabled)
        XCTAssertTrue(fixture.reads.isEmpty)
        XCTAssertTrue(try fixture.outbox.pendingItems().isEmpty)
        XCTAssertEqual(record.localScope.bindingID, identity.opaqueBinding)
        XCTAssertNotEqual(fixture.settings.receiverSettingsGenerationToken, generationBeforeImport)
        for binding in [fixture.identity.opaqueBinding, identity.opaqueBinding] {
            let rawCursor = try fixture.cursors.cursorValue(
                receiverBindingID: binding,
                sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey,
                cursorKind: StepCountSyncBatchFactory.anchoredCursorKind
            )
            let dailyCursor = try fixture.cursors.cursorValue(
                receiverBindingID: binding,
                sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey,
                cursorKind: DailyActivityAggregateSyncPolicy.cursorKind
            )
            XCTAssertNil(rawCursor)
            XCTAssertNil(dailyCursor)
        }
        XCTAssertEqual(try fixture.keys.loadOrCreate(), keysBefore)
        #endif
    }

    func testInterruptedNativePairingProtectsPublishedRequestOnRetryAndRestore() async throws {
        enum Retry: CaseIterable { case retry, sleepHold, restore, superseded }
        try await AppTestRow.run(Retry.allCases) { retry, row in
            try await self.assertInterruptedNativePairingRecovery(
                row, coldBootstrap: retry == .restore, superseded: retry == .superseded,
                protectDirectSleep: retry == .sleepHold
            )
        }
    }

    func testInterruptedNativePairingURLReimportRespectsPublishedRequestAndGeneration() async throws {
        try await checkReimport(text: false)
    }

    func testInterruptedNativePairingTextReimportRespectsPublishedRequestAndGeneration() async throws {
        try await checkReimport(text: true)
    }

    private func checkReimport(text: Bool) async throws {
        enum Input: CaseIterable { case matching, conflicting, superseded }
        try await AppTestRow.run(Input.allCases) { input, row in
            try await self.assertInterruptedNativePairingRecovery(
                row, coldBootstrap: false, superseded: input == .superseded, reimport: !text,
                conflictingReimports: input == .conflicting, textReimport: text
            )
        }
    }

    func testConfirmedPrivateResetClearsPublishedNativePairingWithoutReceipt() async throws {
        let fixture = try MailboxLaunchFixture(representation: .raw, enabled: false, unpaired: true)
        let state = ReceiverPairingStateStore(
            pendingStore: MemoryReceiverTokenStore(), installationIDStore: MemoryReceiverTokenStore(),
            cancellationStore: MemoryReceiverTokenStore()
        )
        let peer = try ExchangePeer()
        let directory = fixture.root.appendingPathComponent("native-private-reset")
        var publications = 0
        let io = NativeMailboxPairingIO(resolve: { _ in
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            return directory
        }, publish: { url, bytes in
            guard url.deletingLastPathComponent().standardizedFileURL.path == directory.standardizedFileURL.path,
                  url.lastPathComponent == "request.hbp"
                else { throw ExchangeFailure.invalidPeer }
            XCTAssertTrue(try XCTUnwrap(state.loadPending()).publicationMayHaveOccurred)
            publications += 1
            try ExchangePeer.write(bytes, to: url)
        }, read: { _ in .missing }, hydrate: { _ in }, wait: { throw ExchangeFailure.responseUnavailable })
        let runtime = try fixture.makeRuntime(cleanup: nil, nativeMailboxIO: io, pairingStateStore: state)
        addTeardownBlock { @MainActor in
            runtime.automaticSyncRuntime.stopAdmission()
            await runtime.automaticSyncRuntime.cancelAndWait()
            await fixture.join(runtime)
            XCTAssertEqual(fixture.ownersStarted, fixture.ownersFinished)
            fixture.removeOwnedStores()
        }
        let keys = try fixture.keys.loadOrCreate()
        await runtime.bootstrap()
        let invitation = try JSONEncoder().encode(peer.invitation())
        let link = try XCTUnwrap(URL(string: "healthbridge://pair?payload=\(ExchangePeer.b64(invitation))"))
        await runtime.viewModel.importPairingURL(link)
        await fixture.join(runtime)
        let pending = try XCTUnwrap(state.loadPending())
        XCTAssertTrue(pending.publicationMayHaveOccurred)
        XCTAssertFalse(pending.nativeCancellationConfirmed)
        XCTAssertEqual(publications, 1)
        XCTAssertTrue(runtime.viewModel.hasPendingPairing)

        await runtime.viewModel.clearPendingOutbox()
        await fixture.join(runtime)

        XCTAssertNil(try state.loadPending())
        XCTAssertFalse(try state.hasPendingCancellation())
        XCTAssertFalse(runtime.viewModel.hasPendingPairing)
        XCTAssertFalse(runtime.viewModel.hasPendingOutboxDeletion)
        XCTAssertFalse(runtime.viewModel.statusIsError, runtime.viewModel.statusMessage)
        XCTAssertTrue(try fixture.settings.receiverSettingsAreCleared())
        XCTAssertEqual(try fixture.keys.loadOrCreate(), keys)
        XCTAssertEqual(publications, 1, "Explicit local reset must not invent remote confirmation")
        XCTAssertFalse(fixture.background.isEnabled)
        XCTAssertTrue(fixture.reads.isEmpty)
    }

    func testUnavailableNativeContainerCanBeCancelledLocally() async throws {
        let fixture = try MailboxLaunchFixture(representation: .raw, enabled: false, unpaired: true)
        let state = ReceiverPairingStateStore(
            pendingStore: MemoryReceiverTokenStore(), installationIDStore: MemoryReceiverTokenStore(),
            cancellationStore: MemoryReceiverTokenStore()
        )
        let peer = try ExchangePeer()
        var resolutions = 0
        var publications = 0
        let io = NativeMailboxPairingIO(resolve: { _ in
            resolutions += 1
            throw ExchangeFailure.responseUnavailable
        }, publish: { _, _ in publications += 1 }, read: { _ in .missing },
            hydrate: { _ in }, wait: { throw ExchangeFailure.responseUnavailable })
        let runtime = try fixture.makeRuntime(cleanup: nil, nativeMailboxIO: io, pairingStateStore: state)
        addTeardownBlock { @MainActor in
            runtime.automaticSyncRuntime.stopAdmission()
            await runtime.automaticSyncRuntime.cancelAndWait()
            await fixture.join(runtime)
            XCTAssertEqual(fixture.ownersStarted, fixture.ownersFinished)
            fixture.removeOwnedStores()
        }
        await runtime.bootstrap()
        let invitation = try JSONEncoder().encode(peer.invitation())
        let link = try XCTUnwrap(URL(string: "healthbridge://pair?payload=\(ExchangePeer.b64(invitation))"))
        await runtime.viewModel.importPairingURL(link)
        await fixture.join(runtime)
        XCTAssertTrue(runtime.viewModel.hasPendingPairing)
        XCTAssertFalse(try XCTUnwrap(state.loadPending()).publicationMayHaveOccurred)
        XCTAssertEqual(resolutions, 1)
        XCTAssertEqual(publications, 0)

        await runtime.viewModel.cancelPendingPairing()
        await fixture.join(runtime)

        XCTAssertNil(try state.loadPending())
        XCTAssertFalse(try state.hasPendingCancellation())
        XCTAssertNil(fixture.settings.terminalCancellationExpectedGeneration)
        XCTAssertFalse(runtime.viewModel.hasPendingPairing)
        XCTAssertFalse(runtime.viewModel.statusIsError, runtime.viewModel.statusMessage)
        XCTAssertEqual(resolutions, 1, "A never-published cancellation must not require the unavailable provider")
        XCTAssertEqual(publications, 0)
        XCTAssertTrue(try fixture.settings.receiverSettingsAreCleared())
    }

    func testPublishedNativeCancellationRequiresAuthenticatedReceiptAndPreservesDirectBinding() async throws {
        enum Receipt: CaseIterable { case immediate, retryInvalid, restore, existingDirect }
        try await AppTestRow.run(Receipt.allCases) { receipt, row in
            try await self.assertPublishedNativeCancellation(
                row, coldBootstrap: receipt == .restore,
                immediateReceipt: receipt == .immediate || receipt == .existingDirect,
                preserveDirect: receipt == .existingDirect
            )
        }
    }

    func testLocallyCommittedNativeCancellationRetriesCleanupAcrossRestart() async throws {
        try await AppTestRow.run([false, true]) { cold, row in
            try await self.assertPublishedNativeCancellation(
                row, coldBootstrap: cold, immediateReceipt: false, locallyCommitted: true
            )
        }
    }

    private func assertPublishedNativeCancellation(
        _ row: AppTestRow, coldBootstrap: Bool, immediateReceipt: Bool, preserveDirect: Bool = false,
        locallyCommitted: Bool = false
    ) async throws {
        let fixture = try MailboxLaunchFixture(representation: .raw, enabled: false, unpaired: true)
        if preserveDirect {
            try fixture.settings.save(
                receiverURLString: "https://receiver.invalid/v1/batches",
                bearerToken: "synthetic-existing-direct"
            )
        }
        let pendingStore = MemoryReceiverTokenStore()
        let state = ReceiverPairingStateStore(
            pendingStore: pendingStore, installationIDStore: MemoryReceiverTokenStore(),
            cancellationStore: MemoryReceiverTokenStore()
        )
        let peer = try ExchangePeer()
        let privateRoot = fixture.root.appendingPathComponent("native-cancel")
        var requests: [Data] = []
        var cancellations: [Data] = []
        var receiptAvailable = immediateReceipt
        let io = NativeMailboxPairingIO(resolve: { descriptor in
            XCTAssertEqual(descriptor, try peer.invitation().mailboxBootstrap)
            let directory = privateRoot.appendingPathComponent(descriptor.invitationID)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            return directory
        }, publish: { url, bytes in
            guard url.standardizedFileURL.path.hasPrefix(privateRoot.standardizedFileURL.path + "/")
                else { throw ExchangeFailure.invalidPeer }
            if FileManager.default.fileExists(atPath: url.path),
               try MailboxRegularFileReader.read(url, maximumBytes: 65_536) != bytes {
                throw MailboxPublicationError.conflict
            }
            let pending = try XCTUnwrap(state.loadPending())
            let request = try XCTUnwrap(pending.sealedRequest)
            XCTAssertTrue(pending.publicationMayHaveOccurred)
            switch url.lastPathComponent {
            case "request.hbp":
                XCTAssertEqual(bytes, request)
                requests.append(bytes)
                if locallyCommitted {
                    try ExchangePeer.write(peer.completion(request: request, pending: pending),
                        to: url.deletingLastPathComponent().appendingPathComponent("completion.hbp"))
                }
            case "cancel.hbp":
                cancellations.append(bytes)
                try ExchangePeer.write(peer.cancelled(cancel: bytes, request: request),
                    to: url.deletingLastPathComponent().appendingPathComponent("cancelled.hbp"))
            default:
                throw ExchangeFailure.invalidPeer
            }
            try ExchangePeer.write(bytes, to: url)
        }, read: { url in
            guard url.standardizedFileURL.path.hasPrefix(privateRoot.standardizedFileURL.path + "/")
                else { throw ExchangeFailure.invalidPeer }
            if locallyCommitted, url.lastPathComponent == "completion.hbp" {
                pendingStore.rejectNextEmptySave = true
                return .available(try Data(contentsOf: url))
            }
            if url.lastPathComponent == "cancel.hbp" {
                return FileManager.default.fileExists(atPath: url.path) ? .available(try Data(contentsOf: url)) : .missing
            }
            guard url.lastPathComponent == "cancelled.hbp", receiptAvailable else { return .missing }
            return .available(try Data(contentsOf: url))
        }, hydrate: { url in
            guard url.standardizedFileURL.path.hasPrefix(privateRoot.standardizedFileURL.path + "/")
                else { throw ExchangeFailure.invalidPeer }
        }, wait: { throw ExchangeFailure.responseUnavailable })
        let initial = try fixture.makeRuntime(cleanup: nil, nativeMailboxIO: io, pairingStateStore: state)
        row.onCleanup {
            initial.automaticSyncRuntime.stopAdmission()
            await initial.automaticSyncRuntime.cancelAndWait()
            await fixture.join(initial)
            XCTAssertEqual(fixture.ownersStarted, fixture.ownersFinished)
            fixture.removeOwnedStores()
        }
        let originalKeys = try fixture.keys.loadOrCreate()
        await initial.bootstrap()
        let invitation = try JSONEncoder().encode(peer.invitation())
        let link = try XCTUnwrap(URL(string: "healthbridge://pair?payload=\(ExchangePeer.b64(invitation))"))
        await initial.viewModel.importPairingURL(link)
        await fixture.join(initial)
        let pending = try XCTUnwrap(state.loadPending())
        let request = try XCTUnwrap(pending.sealedRequest)
        let generation = try XCTUnwrap(pending.nativeExpectedGeneration)
        XCTAssertEqual(requests, [request])
        XCTAssertTrue(pending.publicationMayHaveOccurred)
        let cursorBytes = try Data(contentsOf: fixture.cursors.fileURL)
        let connectionBeforeCancellation = try fixture.settings.currentConnectionRecordV2()
        let cancellationGeneration = fixture.settings.receiverSettingsGenerationToken
        if locallyCommitted {
            XCTAssertFalse(pendingStore.rejectNextEmptySave, "The real pending erase must have been attempted")
            let committed = try XCTUnwrap(connectionBeforeCancellation)
            XCTAssertEqual(committed.activation, .paired(activeTransport: .mailbox))
            XCTAssertEqual(committed.localScope.bindingID, peer.expectedBinding)
            XCTAssertEqual(committed.localScope.generation, try XCTUnwrap(UInt64(generation.dropFirst())) + 1)
        } else {
            XCTAssertEqual(cancellationGeneration, generation)
        }

        await initial.viewModel.cancelPendingPairing()
        await fixture.join(initial)
        XCTAssertEqual(cancellations.count, 1, "App cancellation must publish request-bound native intent")
        var resumed = initial
        if !immediateReceipt {
            XCTAssertEqual(try state.loadPending(), pending)
            XCTAssertEqual(fixture.settings.receiverSettingsGenerationToken, cancellationGeneration)
            XCTAssertTrue(initial.viewModel.hasPendingPairing)
            XCTAssertTrue(initial.viewModel.statusIsError)
            XCTAssertTrue(try state.hasPendingCancellation())

            receiptAvailable = true
            peer.receiptTamper = "requestDigest"
            await initial.viewModel.retryPendingPairing()
            await fixture.join(initial)
            XCTAssertEqual(cancellations.count, 2, "Retry must reach the native exchange despite pending cleanup")
            XCTAssertEqual(try state.loadPending(), pending, "An unrelated receipt cannot erase pending authority")
            XCTAssertEqual(fixture.settings.receiverSettingsGenerationToken, cancellationGeneration)
            XCTAssertTrue(initial.viewModel.hasPendingPairing)
            XCTAssertTrue(initial.viewModel.statusIsError)

            peer.receiptTamper = nil
            if coldBootstrap {
                initial.automaticSyncRuntime.stopAdmission()
                await initial.automaticSyncRuntime.cancelAndWait()
                await fixture.join(initial)
                resumed = try fixture.makeRuntime(cleanup: nil, nativeMailboxIO: io, pairingStateStore: state)
                let restored = resumed
                row.onCleanup {
                    restored.automaticSyncRuntime.stopAdmission()
                    await restored.automaticSyncRuntime.cancelAndWait()
                    await fixture.join(restored)
                }
                await resumed.bootstrap()
            } else {
                await resumed.viewModel.retryPendingPairing()
            }
            await fixture.join(resumed)
            XCTAssertEqual(cancellations.count, 3)
        }
        XCTAssertNil(try state.loadPending())
        XCTAssertFalse(try state.hasPendingCancellation())
        XCTAssertNil(fixture.settings.terminalCancellationExpectedGeneration)
        XCTAssertFalse(resumed.viewModel.hasPendingPairing)
        XCTAssertFalse(resumed.viewModel.statusIsError, resumed.viewModel.statusMessage)
        XCTAssertEqual(resumed.viewModel.receiverSettingsSaved, preserveDirect)
        XCTAssertEqual(try fixture.settings.receiverSettingsAreCleared(), !preserveDirect)
        if locallyCommitted {
            XCTAssertEqual(try fixture.settings.currentConnectionRecordV2()?.activation, .unpaired)
        } else {
            XCTAssertEqual(try fixture.settings.currentConnectionRecordV2(), connectionBeforeCancellation)
        }
        XCTAssertEqual(resumed.viewModel.receiverURLString, fixture.settings.receiverURLString)
        XCTAssertEqual(resumed.viewModel.bearerToken, try fixture.settings.loadBearerToken())
        XCTAssertEqual(requests.count, cancellations.count + 1)
        XCTAssertTrue(requests.allSatisfy { $0 == request })
        XCTAssertEqual(try fixture.keys.loadOrCreate(), originalKeys)
        if locallyCommitted {
            XCTAssertNil(try fixture.cursors.cursorValue(
                receiverBindingID: fixture.identity.opaqueBinding,
                sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey,
                cursorKind: StepCountSyncBatchFactory.anchoredCursorKind
            ))
        } else {
            XCTAssertEqual(try Data(contentsOf: fixture.cursors.fileURL), cursorBytes)
        }
        XCTAssertFalse(fixture.background.isEnabled)
        XCTAssertTrue(fixture.reads.isEmpty)
        XCTAssertTrue(try fixture.outbox.pendingItems().isEmpty)
    }

    private func assertInterruptedNativePairingRecovery(
        _ row: AppTestRow, coldBootstrap: Bool, superseded: Bool, reimport: Bool = false, conflictingReimports: Bool = false,
        textReimport: Bool = false, protectDirectSleep: Bool = false
    ) async throws {
        let fixture = try MailboxLaunchFixture(representation: .raw, enabled: false, unpaired: true)
        let state = ReceiverPairingStateStore(
            pendingStore: MemoryReceiverTokenStore(), installationIDStore: MemoryReceiverTokenStore(),
            cancellationStore: MemoryReceiverTokenStore()
        )
        if protectDirectSleep {
            try fixture.settings.save(
                receiverURLString: "http://127.0.0.1:8765/v1/batches",
                bearerToken: "synthetic-pairing-retry-direct-token", rotateBindingID: true
            )
        }
        let peer = try ExchangePeer()
        let privateRoot = fixture.root.appendingPathComponent("native-resume")
        var requests: [Data] = []
        var completionAvailable = false
        var responseReads = 0
        let io = NativeMailboxPairingIO(resolve: { descriptor in
            XCTAssertEqual(descriptor, try peer.invitation().mailboxBootstrap)
            let directory = privateRoot.appendingPathComponent(descriptor.invitationID)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            return directory
        }, publish: { url, bytes in
            guard url.standardizedFileURL.path.hasPrefix(privateRoot.standardizedFileURL.path + "/"),
                  url.lastPathComponent == "request.hbp" else { throw ExchangeFailure.invalidPeer }
            let pending = try XCTUnwrap(state.loadPending())
            XCTAssertEqual(pending.sealedRequest, bytes)
            XCTAssertTrue(pending.publicationMayHaveOccurred)
            requests.append(bytes)
            try ExchangePeer.write(bytes, to: url)
            try ExchangePeer.write(peer.completion(request: bytes, pending: pending),
                to: url.deletingLastPathComponent().appendingPathComponent("completion.hbp"))
        }, read: { url in
            guard url.standardizedFileURL.path.hasPrefix(privateRoot.standardizedFileURL.path + "/")
                else { throw ExchangeFailure.invalidPeer }
            guard completionAvailable else { return .missing }
            responseReads += 1
            return .available(try Data(contentsOf: url))
        }, hydrate: { url in
            guard url.standardizedFileURL.path.hasPrefix(privateRoot.standardizedFileURL.path + "/")
                else { throw ExchangeFailure.invalidPeer }
        }, wait: { throw ExchangeFailure.responseUnavailable })
        let initial = try fixture.makeRuntime(cleanup: nil, nativeMailboxIO: io, pairingStateStore: state)
        row.onCleanup {
            initial.automaticSyncRuntime.stopAdmission()
            await initial.automaticSyncRuntime.cancelAndWait()
            await fixture.join(initial)
            XCTAssertEqual(fixture.ownersStarted, fixture.ownersFinished)
            fixture.removeOwnedStores()
        }
        let originalKeys = try fixture.keys.loadOrCreate()
        await initial.bootstrap()
        let invitation = try JSONEncoder().encode(peer.invitation())
        let link = try XCTUnwrap(URL(string: "healthbridge://pair?payload=\(ExchangePeer.b64(invitation))"))
        await initial.viewModel.importPairingURL(link)
        await fixture.join(initial)
        XCTAssertEqual(requests.count, 1, "Initial request must reach native publication")
        XCTAssertEqual(responseReads, 0)
        let publishedRequest = try XCTUnwrap(requests.first)
        let pending = try XCTUnwrap(state.loadPending())
        XCTAssertTrue(initial.viewModel.hasPendingPairing)
        XCTAssertTrue(initial.viewModel.statusIsError)
        XCTAssertEqual(initial.viewModel.receiverSettingsSaved, protectDirectSleep)
        let requestGeneration = try XCTUnwrap(pending.nativeExpectedGeneration)
        XCTAssertEqual(fixture.settings.receiverSettingsGenerationToken, requestGeneration)

        if conflictingReimports {
            let originalRecord = try fixture.settings.currentConnectionRecordV2()
            let originalObject = try XCTUnwrap(JSONSerialization.jsonObject(with: invitation) as? [String: Any])
            var conflicts: [[String: Any]] = []
            for (key, value) in [
                ("invitation_secret", "hbi_different_synthetic_invitation"),
                ("expires_at", "2098-01-01T00:00:00Z"),
            ] {
                var changed = originalObject
                changed[key] = value
                conflicts.append(changed)
            }
            let otherPeer = try ExchangePeer(signingByte: 0x41)
            conflicts.append(try XCTUnwrap(JSONSerialization.jsonObject(
                with: JSONEncoder().encode(otherPeer.invitation())) as? [String: Any]))
            var direct = originalObject
            direct.removeValue(forKey: "mailbox_bootstrap")
            direct.removeValue(forKey: "mailbox_protocol_version")
            direct["transport"] = "direct"
            direct["receiver_url"] = "https://synthetic.invalid"
            direct["redeem_url"] = "https://synthetic.invalid/pair/redeem"
            conflicts.append(direct)
            for conflict in conflicts {
                initial.viewModel.pairingImportText = String(
                    decoding: try JSONSerialization.data(withJSONObject: conflict), as: UTF8.self
                )
                await initial.viewModel.importPairingText()
                await fixture.join(initial)
                XCTAssertTrue(initial.viewModel.statusIsError)
                XCTAssertEqual(try state.loadPending(), pending, "Conflicting import must retain the original request")
                XCTAssertEqual(fixture.settings.receiverSettingsGenerationToken, requestGeneration,
                    "Rejected invitation must not invalidate the original native authority")
                XCTAssertEqual(try fixture.settings.currentConnectionRecordV2(), originalRecord)
                XCTAssertEqual(requests.count, 1)
                XCTAssertEqual(responseReads, 0)
            }
        }

        if superseded {
            _ = try fixture.settings.invalidateReceiverSettingsGeneration()
        }
        let beforeRetry = try fixture.settings.currentConnectionRecordV2()
        completionAvailable = true
        if protectDirectSleep {
            let installationID = try state.loadOrCreateInstallationID()
            let previous = SleepSyncBatchFactory.makeManifestReservation(
                receiverSettingsGeneration: requestGeneration, historyDepth: .allAvailable, historyStartDate: nil,
                sourceKey: "apple_health.phone.\(installationID.lowercased())", baselineResetEpoch: 1
            )
            try fixture.background.markPendingObserverTypeCodes(["sleep_analysis"])
            let generations = try fixture.background.loadPendingObserverTypeCodeGenerations()
            let (item, sleepPending) = try HealthBridgeCompanionResetAdmissionTests.stageSleepForConnectionTransition(
                settings: fixture.settings, outbox: fixture.outbox, store: fixture.sleep,
                previous: previous, generations: generations
            )
            let cleanup = try HealthBridgeCompanionResetAdmissionTests.recordPayloadlessSleepCleanup(
                item, pending: sleepPending, outbox: fixture.outbox, store: fixture.sleep
            )

            await initial.viewModel.retryPendingPairing()
            await fixture.join(initial)

            XCTAssertTrue(initial.viewModel.statusIsError)
            XCTAssertEqual(try fixture.settings.currentConnectionRecordV2(), beforeRetry)
            XCTAssertEqual(try state.loadPending(), pending, "The published native request keeps its original authority.")
            XCTAssertEqual(requests, [publishedRequest])
            XCTAssertEqual(responseReads, 0)
            XCTAssertNil(try fixture.sleep.loadPendingTransition())
            XCTAssertEqual(try fixture.sleep.loadManifest(), sleepPending.manifest)
            XCTAssertNil(try fixture.outbox.directSleepCleanupIntent(for: cleanup))
            XCTAssertNil(try fixture.outbox.directFinalizationRecordReady(receiverIdentity: sleepPending.receiverBindingID))
            XCTAssertTrue(try fixture.background.loadPendingObserverTypeCodeGenerations().isEmpty)
        }
        let resumed: HealthBridgeCompanionApplicationRuntime
        if coldBootstrap {
            initial.automaticSyncRuntime.stopAdmission()
            await initial.automaticSyncRuntime.cancelAndWait()
            await fixture.join(initial)
            resumed = try fixture.makeRuntime(cleanup: nil, nativeMailboxIO: io, pairingStateStore: state)
            row.onCleanup {
                resumed.automaticSyncRuntime.stopAdmission()
                await resumed.automaticSyncRuntime.cancelAndWait()
                await fixture.join(resumed)
            }
            await resumed.bootstrap()
        } else {
            resumed = initial
            if textReimport {
                resumed.viewModel.pairingImportText = String(decoding: invitation, as: UTF8.self)
                await resumed.viewModel.importPairingText()
            } else if reimport {
                await resumed.viewModel.importPairingURL(link)
            } else {
                await resumed.viewModel.retryPendingPairing()
            }
        }
        await fixture.join(resumed)
        if superseded {
            XCTAssertTrue(resumed.viewModel.statusIsError)
            XCTAssertFalse(resumed.viewModel.receiverSettingsSaved)
            XCTAssertEqual(try state.loadPending(), pending)
            XCTAssertEqual(try fixture.settings.currentConnectionRecordV2(), beforeRetry)
            XCTAssertEqual(requests.count, 1, "Stale authority must not republish")
            XCTAssertEqual(responseReads, 0, "Stale authority must not read a completion")
        } else {
            XCTAssertEqual(resumed.viewModel.setupState, .ready, resumed.viewModel.statusMessage)
            XCTAssertFalse(resumed.viewModel.statusIsError)
            XCTAssertTrue(resumed.viewModel.receiverSettingsSaved)
            XCTAssertNil(try state.loadPending())
            XCTAssertEqual(requests.count, 2)
            XCTAssertGreaterThan(responseReads, 0)
            let record = try XCTUnwrap(fixture.settings.currentConnectionRecordV2())
            XCTAssertEqual(record.activation, .paired(activeTransport: .mailbox))
            XCTAssertEqual(record.localScope.bindingID, peer.expectedBinding)
            let requestGenerationNumber = try XCTUnwrap(UInt64(requestGeneration.dropFirst()))
            XCTAssertEqual(record.localScope.generation, requestGenerationNumber + 1)
            if protectDirectSleep {
                let direct = DirectHTTPConnectionConfigurationV1(
                    receiverURLString: "http://127.0.0.1:8765/v1/batches",
                    bearerToken: "synthetic-pairing-retry-direct-token"
                )
                XCTAssertEqual(record.transportConfigurations, [
                    .directHTTP(activation: .inactive, configuration: direct),
                    .mailbox(activation: .active, configuration: MailboxConnectionConfigurationV1()),
                ])
                XCTAssertEqual(fixture.settings.receiverURLString, direct.receiverURLString)
            } else {
                XCTAssertTrue(fixture.settings.receiverURLString.isEmpty)
            }
        }
        XCTAssertTrue(requests.allSatisfy { $0 == publishedRequest })
        XCTAssertEqual(try fixture.keys.loadOrCreate(), originalKeys)
        if !protectDirectSleep {
            XCTAssertTrue(try fixture.settings.loadBearerToken().isEmpty)
        }
        XCTAssertFalse(fixture.background.isEnabled)
        XCTAssertTrue(fixture.reads.isEmpty)
        XCTAssertTrue(try fixture.outbox.pendingItems().isEmpty)
    }

    func testURLFreeMailboxConnectionCheckUsesCommittedIdentityWithoutHTTPOrSync() async throws {
        let (fixture, runtime) = try makeFixture(representation: .raw, enabled: false, mailboxOnly: true)
        await runtime.bootstrap()
        await fixture.join(runtime)

        let record = try XCTUnwrap(fixture.settings.currentConnectionRecordV2())
        let generation = fixture.settings.receiverSettingsGenerationToken
        let keys = try fixture.keys.loadOrCreate()
        let cursorBytes = try Data(contentsOf: fixture.cursors.fileURL)
        let deliveryConstructions = fixture.deliveryConstructions
        XCTAssertEqual(record.activation, .paired(activeTransport: .mailbox))
        XCTAssertEqual(record.mailboxIdentity, .available(fixture.identity))
        XCTAssertEqual(record.localScope.bindingID, fixture.identity.opaqueBinding)
        XCTAssertEqual(fixture.settings.receiverBindingID, record.localScope.bindingID)
        XCTAssertEqual(try fixture.keys.publicSummary().state, .active)
        XCTAssertEqual(keys.signingKeyID, fixture.identity.deviceSigningKeyID)
        XCTAssertEqual(keys.agreementKeyID, fixture.identity.deviceAgreementKeyID)
        XCTAssertTrue(runtime.viewModel.receiverSettingsSaved)
        XCTAssertEqual(runtime.viewModel.setupState, .ready)
        XCTAssertFalse(runtime.viewModel.canSaveReceiverSettings)
        XCTAssertTrue(runtime.viewModel.receiverURLString.isEmpty)
        XCTAssertTrue(runtime.viewModel.bearerToken.isEmpty)
        XCTAssertTrue(fixture.settings.receiverURLString.isEmpty)
        XCTAssertTrue(try fixture.settings.loadBearerToken().isEmpty)
        XCTAssertFalse(runtime.viewModel.backgroundSyncRequestedEnabled)
        XCTAssertFalse(runtime.viewModel.backgroundSyncEnabled)
        XCTAssertFalse(runtime.viewModel.automaticSyncToggleIsOn)
        XCTAssertFalse(fixture.background.isEnabled)
        XCTAssertTrue(fixture.reads.isEmpty)
        XCTAssertTrue(try fixture.outbox.pendingItems().isEmpty)
        XCTAssertTrue(runtime.viewModel.canSendConnectionTest,
            "A ready URL-free Mailbox connection must admit its connection check without HTTP editor credentials")

        let syncMessage = runtime.viewModel.statusMessage
        let syncIsError = runtime.viewModel.statusIsError
        XCTAssertNil(runtime.viewModel.connectionCheckNotice)
        // MailboxLaunchNoNetworkURLProtocol fails the test on any HTTP request.
        await runtime.viewModel.checkConnection()

        XCTAssertEqual(fixture.deliveryConstructions, deliveryConstructions + 1,
            "Connection check must construct the real fixture-local Mailbox delivery exactly once")
        XCTAssertEqual(runtime.viewModel.statusIsError, syncIsError)
        XCTAssertEqual(runtime.viewModel.statusMessage, syncMessage)
        XCTAssertNil(runtime.viewModel.lastAcceptedTransferObservation)
        let notice = try XCTUnwrap(runtime.viewModel.connectionCheckNotice)
        XCTAssertFalse(notice.isError)
        XCTAssertEqual(notice.message,
            "Mailbox folder is ready on this iPhone. Receiver delivery has not been verified.")
        XCTAssertTrue(runtime.viewModel.receiverSettingsSaved)
        XCTAssertEqual(runtime.viewModel.setupState, .ready)
        XCTAssertFalse(runtime.viewModel.canSaveReceiverSettings)
        XCTAssertTrue(runtime.viewModel.receiverURLString.isEmpty)
        XCTAssertTrue(runtime.viewModel.bearerToken.isEmpty)
        XCTAssertTrue(fixture.settings.receiverURLString.isEmpty)
        XCTAssertTrue(try fixture.settings.loadBearerToken().isEmpty)
        XCTAssertFalse(runtime.viewModel.backgroundSyncRequestedEnabled)
        XCTAssertFalse(runtime.viewModel.backgroundSyncEnabled)
        XCTAssertFalse(runtime.viewModel.automaticSyncToggleIsOn)
        XCTAssertFalse(fixture.background.isEnabled)
        XCTAssertTrue(fixture.reads.isEmpty)
        XCTAssertTrue(try fixture.outbox.pendingItems().isEmpty)
        XCTAssertEqual(try fixture.settings.currentConnectionRecordV2(), record)
        XCTAssertEqual(fixture.settings.receiverSettingsGenerationToken, generation)
        XCTAssertEqual(try fixture.keys.loadOrCreate(), keys)
        XCTAssertEqual(try Data(contentsOf: fixture.cursors.fileURL), cursorBytes)
    }

    func testMailboxColdRestoreIsReadyWithAutomaticSyncExplicitlyOff() async throws {
        try await AppTestRow.run([false, true]) { mailboxOnly, row in
            try await self.assertMailboxColdRestoreIsReady(row, mailboxOnly: mailboxOnly)
        }
    }

    func testConfirmedPrivateResetUnpairsLostKeyMailboxWithoutRegeneratingKeys() async throws {
        // Given: Keychain material survives but the local trust files are lost.
        let fixture = try MailboxLaunchFixture(
            representation: .raw, enabled: false, mailboxOnly: true
        )
        try fixture.keychain.removeTrust(service: fixture.keyService, record: .expectedIdentity)
        try fixture.keychain.removeTrust(service: fixture.keyService, record: .monotonicGeneration)
        let runtime = try fixture.makeRuntime(cleanup: nil)
        addTeardownBlock { @MainActor in
            await runtime.viewModel.waitForAutomaticSyncDisableCleanup()
            await fixture.join(runtime)
            runtime.automaticSyncRuntime.stopAdmission()
            await runtime.automaticSyncRuntime.cancelAndWait()
            await fixture.join(runtime)
            XCTAssertEqual(fixture.ownersStarted, fixture.ownersFinished)
            fixture.removeOwnedStores()
        }
        await runtime.bootstrap()
        await fixture.join(runtime)
        XCTAssertEqual(runtime.viewModel.mailboxKeyDiagnosticState, .lost)
        XCTAssertFalse(runtime.viewModel.canSendConnectionTest)
        XCTAssertFalse(runtime.viewModel.canResetLostMailboxConnectionKey)

        // When: the user explicitly confirms private sync-state reset.
        await runtime.viewModel.clearPendingOutbox()
        await fixture.join(runtime)

        // Then: key replacement remains explicit, but its recovery is reachable.
        XCTAssertTrue(try fixture.settings.receiverSettingsAreCleared())
        XCTAssertEqual(fixture.keys.diagnosticState(), .lost)
        XCTAssertTrue(runtime.viewModel.canResetLostMailboxConnectionKey)
        XCTAssertTrue(try fixture.outbox.pendingItems().isEmpty)
        XCTAssertTrue(fixture.reads.isEmpty)
    }

    func testConfirmedPrivateResetKeepsHealthyMailboxConnection() async throws {
        // Given: a healthy committed Mailbox connection with automatic sync off.
        let (fixture, runtime) = try makeFixture(
            representation: .raw, enabled: false, mailboxOnly: true
        )
        await runtime.bootstrap()
        await fixture.join(runtime)
        let record = try fixture.settings.currentConnectionRecordV2()
        let keys = try fixture.keys.loadOrCreate()
        XCTAssertTrue(runtime.viewModel.canSendConnectionTest)
        let transferStore = makeResetTestTransferStore(root: fixture.root, defaults: fixture.defaults)
        let transfer = LastAcceptedTransferObservation(
            bindingID: try XCTUnwrap(fixture.settings.receiverBindingID),
            generation: fixture.settings.receiverSettingsGenerationToken,
            observedAt: Date(timeIntervalSince1970: 1_700_000_000), evidenceKind: .mailboxCommit
        )
        transferStore.record(transfer)
        XCTAssertEqual(transferStore.load(bindingID: transfer.bindingID, generation: transfer.generation), transfer)

        // When: the user explicitly resets local sync progress.
        await runtime.viewModel.clearPendingOutbox()
        await fixture.join(runtime)

        // Then: healthy connection authority and keys are not discarded.
        XCTAssertEqual(try fixture.settings.currentConnectionRecordV2(), record)
        XCTAssertEqual(try fixture.keys.loadOrCreate(), keys)
        XCTAssertNil(transferStore.load(bindingID: transfer.bindingID, generation: transfer.generation))
        XCTAssertTrue(runtime.viewModel.canSendConnectionTest)
        XCTAssertTrue(fixture.reads.isEmpty)
    }

    func testConfirmedPrivateResetKeepsDirectConnectionWithLostMailboxKeys() async throws {
        // Given: Direct is paired while the unused Mailbox trust files are lost.
        let fixture = try MailboxLaunchFixture(
            representation: .raw, enabled: false, unpaired: true
        )
        try fixture.settings.save(
            receiverURLString: "https://receiver.example/v1/batches",
            bearerToken: "synthetic-direct-credential"
        )
        try fixture.keychain.removeTrust(service: fixture.keyService, record: .expectedIdentity)
        try fixture.keychain.removeTrust(service: fixture.keyService, record: .monotonicGeneration)
        let runtime = try fixture.makeRuntime(cleanup: nil)
        addTeardownBlock { @MainActor in
            await runtime.viewModel.waitForAutomaticSyncDisableCleanup()
            await fixture.join(runtime)
            runtime.automaticSyncRuntime.stopAdmission()
            await runtime.automaticSyncRuntime.cancelAndWait()
            await fixture.join(runtime)
            XCTAssertEqual(fixture.ownersStarted, fixture.ownersFinished)
            fixture.removeOwnedStores()
        }
        await runtime.bootstrap()
        await fixture.join(runtime)
        let record = try fixture.settings.currentConnectionRecordV2()
        XCTAssertEqual(fixture.settings.activeTransport, .directHTTP)
        XCTAssertEqual(fixture.keys.diagnosticState(), .lost)

        // When: the user explicitly resets local sync progress.
        await runtime.viewModel.clearPendingOutbox()
        await fixture.join(runtime)

        // Then: unused Mailbox key loss must not remove Direct authority.
        XCTAssertEqual(try fixture.settings.currentConnectionRecordV2(), record)
        XCTAssertEqual(try fixture.settings.loadBearerToken(), "synthetic-direct-credential")
        XCTAssertEqual(fixture.keys.diagnosticState(), .lost)
        XCTAssertTrue(runtime.viewModel.canSendConnectionTest)
        XCTAssertTrue(fixture.reads.isEmpty)
    }

    private func assertMailboxColdRestoreIsReady(_ row: AppTestRow, mailboxOnly: Bool) async throws {
        let (fixture, runtime) = try makeFixture(row: row, representation: .raw, enabled: false, mailboxOnly: mailboxOnly)
        let record = try XCTUnwrap(fixture.settings.currentConnectionRecordV2())
        let keys = try fixture.keys.loadOrCreate()
        let generation = fixture.settings.receiverSettingsGenerationToken

        await runtime.bootstrap()
        await fixture.join(runtime)

        XCTAssertTrue(runtime.viewModel.receiverSettingsSaved)
        XCTAssertEqual(runtime.viewModel.setupState, .ready)
        XCTAssertFalse(runtime.viewModel.automaticSyncToggleIsOn)
        XCTAssertFalse(fixture.background.isEnabled)
        XCTAssertFalse(runtime.viewModel.automaticSyncRuntimeIsReady)
        XCTAssertEqual(try fixture.settings.currentConnectionRecordV2(), record)
        XCTAssertEqual(fixture.settings.receiverSettingsGenerationToken, generation)
        XCTAssertEqual(try fixture.keys.loadOrCreate(), keys)
        XCTAssertEqual(try Data(contentsOf: fixture.cursors.fileURL), fixture.initialCursorBytes)
        XCTAssertTrue(try fixture.outbox.pendingItems().isEmpty)
        XCTAssertTrue(fixture.reads.isEmpty)
    }

    func testReadyMailboxForegroundLaunchResumesDurablePendingWithEmptyOutbox() async throws {
        try await AppTestRow.run(MailboxLaunchFixture.Representation.allCases) { representation, row in
            let (fixture, runtime) = try makeFixture(row: row, representation: representation)
            await runtime.bootstrap()
            await fixture.join(runtime)
            XCTAssertTrue(runtime.viewModel.automaticSyncRuntimeIsReady)
            try await fixture.arm(runtime)
            let deliveryCalls = fixture.deliveryConstructions

            runtime.runForegroundCatchUpIfNeeded()
            await fixture.join(runtime)

            XCTAssertGreaterThan(fixture.deliveryConstructions, deliveryCalls,
                "The real foreground mailbox path must enter and naturally return.")
            try await fixture.assertCollectedAndAcknowledge()
        }
    }

    func testMailboxBootstrapResumesPreReadyDurableObserverWithoutSecondTrigger() async throws {
        try await AppTestRow.run(MailboxLaunchFixture.Representation.allCases) { representation, row in
            let entered = expectation(description: "actual bootstrap cleanup entered")
            let barrier = BlockingBootstrapCleanup(onStart: { entered.fulfill() }, onCancel: {})
            let (fixture, runtime) = try makeFixture(row: row, representation: representation, cleanup: barrier)
            fixture.offerData = true
            runtime.prepareForBackgroundLaunch()
            let bootstrap = Task { @MainActor in await runtime.bootstrap() }
            row.onCleanup {
                barrier.release()
                await bootstrap.value
            }
            await fulfillment(of: [entered], timeout: 5)
            XCTAssertFalse(runtime.viewModel.automaticSyncRuntimeIsReady)
            XCTAssertTrue(fixture.reads.isEmpty)
            try fixture.admitObserver(runtime)
            let admitted = try fixture.pending()
            XCTAssertEqual(admitted.keys.sorted(), ["steps"])

            barrier.release()
            await bootstrap.value
            await fixture.join(runtime)

            XCTAssertTrue(runtime.viewModel.automaticSyncRuntimeIsReady)
            XCTAssertGreaterThan(fixture.deliveryConstructions, 0,
                "Bootstrap activation must reach actual mailbox reconciliation.")
            XCTAssertEqual(try fixture.pending(), admitted)
            try await fixture.assertCollectedAndAcknowledge()
        }
    }

    #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
    private enum RecoveryOpportunity: CaseIterable { case unlock, refresh, processing }

    private func checkLockedRefreshWithOnlyMailboxRecoveryMarker(_ opportunity: RecoveryOpportunity) async throws {
        let (fixture, runtime) = try makeFixture(representation: .raw, mailboxOnly: true)
        await runtime.bootstrap()
        await fixture.join(runtime)
        try await fixture.arm(runtime)
        let store = fixture.background
        try store.clearPendingObserverTypeCodes(matching: fixture.pending(), typeCodes: ["steps"])
        let scope = runtime.viewModel.automaticSyncConnectionGeneration
        XCTAssertTrue(store.recordMissedObserver(scope: scope))
        var refreshes = 0
        BackgroundRefreshScheduler.simulateColdLaunch()
        BackgroundRefreshScheduler.submitRefreshForTesting = { _ in refreshes += 1 }
        defer {
            BackgroundRefreshScheduler.submitRefreshForTesting = nil
            BackgroundRefreshScheduler.simulateColdLaunch()
        }
        runtime.viewModel.protectedDataAvailable = { false }
        await runtime.handleBackgroundRefresh()
        XCTAssertEqual(fixture.refreshesConsumed, 1)
        XCTAssertTrue(fixture.reads.isEmpty)
        XCTAssertTrue(try fixture.pending().isEmpty)
        XCTAssertTrue(store.needsObserverRecovery(scope: scope))
        XCTAssertEqual(refreshes, 0)

        runtime.viewModel.protectedDataAvailable = { true }
        switch opportunity {
        case .unlock: runtime.automaticSyncRuntime.protectedDataDidBecomeAvailable()
        case .refresh: await runtime.handleBackgroundRefresh()
        case .processing: _ = await runtime.automaticSyncRuntime.handleDirectProcessing()
        }
        await fixture.join(runtime)
        await BackgroundRefreshScheduler.finishSubmissions()
        XCTAssertEqual(refreshes, 1)
        XCTAssertFalse(store.needsObserverRecovery(scope: scope))
        XCTAssertEqual(fixture.reads, ["raw"])
        XCTAssertNotNil(try fixture.pending()["steps"])
        XCTAssertEqual(try fixture.outbox.pendingItems().count, 1)
        try fixture.assertOldProgress(allowRawProjectionTurn: true)
    }
    #endif

    func testScheduledRefreshProcessesSameMailboxDurablePending() async throws {
        #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        for opportunity in RecoveryOpportunity.allCases {
            try await checkLockedRefreshWithOnlyMailboxRecoveryMarker(opportunity)
        }
        #endif
        try await AppTestRow.run(MailboxLaunchFixture.Representation.allCases) { representation, row in
            let (fixture, runtime) = try makeFixture(row: row, representation: representation)
            await runtime.bootstrap()
            await fixture.join(runtime)
            try await fixture.arm(runtime)

            await runtime.handleBackgroundRefresh()
            await fixture.join(runtime)

            XCTAssertEqual(fixture.refreshesConsumed, 1)
            XCTAssertGreaterThan(fixture.ownersStarted, 0)
            XCTAssertEqual(fixture.ownersFinished, fixture.ownersStarted)
            XCTAssertEqual(fixture.diagnostics.latestRecord?.triggerReason, .scheduledRefresh)
            XCTAssertNotNil(fixture.background.lastRun?.finishedAt)
            try await fixture.assertCollectedAndAcknowledge()
        }
    }

    func testMailboxFirstRawStepsACKWithNoPriorAnchorOpensDailyCollection() async throws {
        enum Input: CaseIterable { case added, deleted, paged }
        try await AppTestRow.run(Input.allCases) { input, row in
            try await assertFirstRawStepsACKOpensDailyCollection(row, deleteAddedStep: input == .deleted, paged: input == .paged)
        }
    }

    private func assertFirstRawStepsACKOpensDailyCollection(_ row: AppTestRow, deleteAddedStep: Bool, paged: Bool) async throws {
        let (fixture, runtime) = try makeFixture(row: row, representation: .raw, hasPriorRawAnchor: false)
        let binding = fixture.identity.opaqueBinding
        let source = HealthBridgeAppleHealthSource.phone.sourceKey
        let rawKind = StepCountSyncBatchFactory.anchoredCursorKind
        let fallbackKind = GenericQuantitySyncBatchFactory.automaticAnchoredCursorKind(for: "steps")
        func cursor(_ kind: String) throws -> String? {
            try fixture.cursors.cursorValue(receiverBindingID: binding, sourceKey: source, cursorKind: kind)
        }

        await runtime.bootstrap()
        await fixture.join(runtime)
        try await fixture.arm(runtime)
        fixture.deleteAddedStep = deleteAddedStep
        fixture.pageRawSteps = paged
        let pending = try fixture.pending()
        let generation = try XCTUnwrap(pending["steps"])
        XCTAssertNil(try cursor(rawKind))
        XCTAssertNil(try cursor(fallbackKind))

        await runtime.handleBackgroundRefresh()
        await fixture.join(runtime)
        XCTAssertEqual(fixture.reads, ["raw"])
        let raw = try XCTUnwrap(fixture.outbox.pendingItems().first)
        XCTAssertEqual(raw.deliveryState?.phase, .providerObserved)
        if deleteAddedStep {
            let batch = try JSONDecoder().decode(HealthBridgeBatchV1.self, from: Data(contentsOf: raw.fileURL))
            XCTAssertTrue(batch.samples.isEmpty)
            XCTAssertEqual(batch.deletedRecords.filter { $0.clientRecordID.hasPrefix("hk-step-sample-") }.count, 1)
        }
        XCTAssertNil(try cursor(fallbackKind), "Publishing raw bytes is not an ACK.")
        XCTAssertNil(try cursor("acknowledged_raw." + fallbackKind))

        await runtime.handleBackgroundRefresh()
        await fixture.join(runtime)
        XCTAssertEqual(fixture.reads, ["raw"], "A published but unacknowledged item must still block collection.")
        let pages = try fixture.outbox.pendingItems()
        XCTAssertEqual(pages.count, paged ? 2 : 1)
        XCTAssertEqual(pages.first?.id, raw.id)
        XCTAssertEqual(try fixture.pending(), pending)

        try await fixture.acknowledge(raw)
        if paged {
            XCTAssertNil(try cursor(fallbackKind))
            await runtime.handleBackgroundRefresh()
            await fixture.join(runtime)
            XCTAssertEqual(fixture.reads, ["raw"])
            XCTAssertEqual(try fixture.pending(), pending)
            let last = try XCTUnwrap(fixture.outbox.pendingItems().first)
            XCTAssertEqual(last.id, pages.last?.id)
            try await fixture.acknowledge(last)
        }
        XCTAssertEqual(try cursor(fallbackKind), fixture.nextAnchor)
        XCTAssertEqual(try cursor("acknowledged_raw." + fallbackKind) != nil, !deleteAddedStep)
        XCTAssertNil(try cursor(rawKind), "An automatic bounded read must not establish the shared anchor.")
        XCTAssertFalse(fixture.proofs.hasUploadedRecords(lane: .steps, receiverBindingID: binding))
        XCTAssertEqual(try fixture.pending(), pending, "A raw ACK does not satisfy the observer's daily coverage.")

        await runtime.handleBackgroundRefresh()
        await fixture.join(runtime)
        XCTAssertEqual(fixture.reads, ["raw", "daily"], "The first post-ACK read must be daily even with raw data still available.")
        let daily = try XCTUnwrap(fixture.outbox.pendingItems().first)
        let batch = try JSONDecoder().decode(HealthBridgeBatchV1.self, from: Data(contentsOf: daily.fileURL))
        XCTAssertFalse(batch.samples.isEmpty)
        XCTAssertTrue(batch.samples.allSatisfy { $0.metadata["sample_kind"] == "daily_aggregate" })
        XCTAssertFalse(try fixture.outbox.hasPendingGenerationRetirement(typeCode: "steps", generation: generation))
        try await fixture.acknowledge(daily)
        XCTAssertEqual(try fixture.pending(), pending, "The priority turn may not retire later unread raw work.")
    }

    func testMailboxAcknowledgedStepsProjectionRetriesAfterDailyReadFailure() async throws {
        enum RawOutcome: CaseIterable { case readFailure, admissionFailure, queued }
        try await AppTestRow.run(RawOutcome.allCases) { raw, row in
            let (fixture, runtime) = try makeFixture(row: row, representation: .raw)
            await runtime.bootstrap()
            await fixture.join(runtime)
            try await fixture.arm(runtime)

            await runtime.handleBackgroundRefresh()
            await fixture.join(runtime)
            try await fixture.assertCollectedAndAcknowledge()
            let admitted = try fixture.pending()
            let generation = try XCTUnwrap(admitted["steps"])
            let freshAnchor = try HealthKitAnchorCursorCodec.encode(HKQueryAnchor(fromValue: 43))
            fixture.followUpRawAnchor = freshAnchor
            fixture.failDailyStepsRead = true

            await runtime.handleBackgroundRefresh()
            await fixture.join(runtime)
            XCTAssertEqual(fixture.reads, ["raw", "daily"], "The raw ACK must open one actual daily query.")
            XCTAssertTrue(try fixture.outbox.pendingItems().isEmpty, "The daily query threw before enqueue.")
            XCTAssertEqual(try fixture.pending(), admitted)

            fixture.failRawStepsRead = raw == .readFailure
            let sequenceURL = fixture.outbox.directoryURL.appendingPathComponent(".fifo-sequence")
            let sequenceBytes = try Data(contentsOf: sequenceURL)
            let orderURL = fixture.outbox.observationURL
            let orderBytes = try Data(contentsOf: orderURL)
            if raw == .admissionFailure {
                var sequence = try XCTUnwrap(JSONSerialization.jsonObject(with: sequenceBytes) as? [String: Any])
                sequence["nextSequence"] = NSNumber(value: UInt64.max - 1)
                try JSONSerialization.data(withJSONObject: sequence).write(to: sequenceURL, options: .atomic)
            }
            // Keep statistics unavailable until raw has had its opportunity.
            await runtime.handleBackgroundRefresh()
            await fixture.join(runtime)
            XCTAssertEqual(fixture.reads, ["raw", "daily", "raw"])
            if raw == .admissionFailure {
                // Undo the injected exhaustion in both durable counters. No
                // payload using the artificial sequence was admitted.
                try orderBytes.write(to: orderURL, options: .atomic)
                try sequenceBytes.write(to: sequenceURL, options: .atomic)
            }
            if raw != .queued {
                XCTAssertTrue(try fixture.outbox.pendingItems().isEmpty)
            } else {
                let freshRaw = try XCTUnwrap(fixture.outbox.pendingItems().first)
                let batch = try JSONDecoder().decode(HealthBridgeBatchV1.self, from: Data(contentsOf: freshRaw.fileURL))
                XCTAssertEqual(batch.samples.map { $0.metadata["sample_kind"] }, ["raw_quantity"])
                XCTAssertEqual(batch.sync.cursors.first {
                    $0.cursorKind == StepCountSyncBatchFactory.anchoredCursorKind
                }?.cursorValue, freshAnchor)
                await runtime.handleBackgroundRefresh()
                await fixture.join(runtime)
                XCTAssertEqual(fixture.reads, ["raw", "daily", "raw"], "Daily must wait for the fresh raw FIFO head.")
                XCTAssertEqual(try fixture.outbox.pendingItems().map(\.id), [freshRaw.id])
                try await fixture.acknowledge(freshRaw)
            }
            XCTAssertEqual(try fixture.pending(), admitted)

            fixture.failDailyStepsRead = false
            await runtime.handleBackgroundRefresh()
            await fixture.join(runtime)
            XCTAssertEqual(fixture.reads, ["raw", "daily", "raw", "daily"],
                "Recovered daily statistics must be queried even when the intervening raw read still fails.")
            let items = try fixture.outbox.pendingItems()
            XCTAssertEqual(items.count, 1)
            let daily = try XCTUnwrap(items.first)
            let batch = try JSONDecoder().decode(HealthBridgeBatchV1.self, from: Data(contentsOf: daily.fileURL))
            XCTAssertFalse(batch.samples.isEmpty)
            XCTAssertTrue(batch.samples.allSatisfy { $0.metadata["sample_kind"] == "daily_aggregate" })
            XCTAssertFalse(try fixture.outbox.hasPendingGenerationRetirement(typeCode: "steps", generation: generation))
            try await fixture.acknowledge(daily)
            XCTAssertEqual(try fixture.pending(), admitted, "A projection turn cannot retire unread raw work.")
        }
    }

    func testMailboxPreACKCursorComparisonRejectsOtherReceiverProjectionTurnMutation() throws {
        let (fixture, _) = try makeFixture(representation: .raw)
        let kind = "mailbox_steps_projection_turn"
        let source = HealthBridgeAppleHealthSource.phone.sourceKey
        let unrelatedBinding = Data(repeating: 0x55, count: 32).base64URLEncodedString()
        try fixture.cursors.saveCursorValue("old", receiverBindingID: unrelatedBinding, sourceKey: source, cursorKind: kind)
        let decoder = JSONDecoder()
        let before = try decoder.decode([String: String].self, from: Data(contentsOf: fixture.cursors.fileURL))
        try fixture.cursors.saveCursorValue("turn", receiverBindingID: fixture.identity.opaqueBinding, sourceKey: source, cursorKind: kind)
        let scopedTurnOnly = try decoder.decode([String: String].self, from: Data(contentsOf: fixture.cursors.fileURL))
        XCTAssertEqual(fixture.preACKCursorMap(before, allowRawProjectionTurn: true),
                       fixture.preACKCursorMap(scopedTurnOnly, allowRawProjectionTurn: true))
        XCTAssertNotEqual(fixture.preACKCursorMap(before, allowRawProjectionTurn: false),
                          fixture.preACKCursorMap(scopedTurnOnly, allowRawProjectionTurn: false))

        try fixture.cursors.saveCursorValue("changed", receiverBindingID: unrelatedBinding, sourceKey: source, cursorKind: kind)
        let unrelatedTurnChanged = try decoder.decode([String: String].self, from: Data(contentsOf: fixture.cursors.fileURL))
        for allowRawProjectionTurn in [true, false] {
            XCTAssertNotEqual(fixture.preACKCursorMap(scopedTurnOnly, allowRawProjectionTurn: allowRawProjectionTurn),
                              fixture.preACKCursorMap(unrelatedTurnChanged, allowRawProjectionTurn: allowRawProjectionTurn))
        }
    }

    func testActiveSceneACKAdmission() async throws {
        let (fixture, runtime) = try makeFixture(representation: .raw)
        await runtime.bootstrap()
        await fixture.join(runtime)
        try await fixture.arm(runtime)
        let item = try fixture.enqueueWaitingSteps()
        _ = try await fixture.delivery().publishPendingFIFOHead()
        let pending = try fixture.pending()
        var now: TimeInterval = 0
        runtime.viewModel.automaticMailboxPolicy.uptime = { now }
        for _ in 0..<2 {
            now += 10 // A later scene after the previous ACK probe's retry deadline.
            let owners = fixture.ownersStarted
            let calls = fixture.deliveryConstructions
            runtime.runForegroundCatchUpIfNeeded()
            runtime.runForegroundCatchUpIfNeeded()
            await fixture.join(runtime)
            let after = fixture.deliveryConstructions
            XCTAssertGreaterThan(after, calls)
            XCTAssertEqual(fixture.ownersStarted, owners + 1)
            runtime.runForegroundCatchUpIfNeeded()
            await fixture.join(runtime)
            XCTAssertEqual(fixture.ownersFinished, owners + 1)
            XCTAssertEqual(fixture.deliveryConstructions, after)
            XCTAssertTrue(fixture.reads.isEmpty)
            XCTAssertEqual(try fixture.pending(), pending)
            XCTAssertEqual(try fixture.outbox.pendingItems().map(\.id), [item.id])
            runtime.noteSceneLeftActive()
            await fixture.join(runtime)
            XCTAssertEqual(fixture.deliveryConstructions, after)
        }
    }

    func testBootstrapWaitersAndGrantCancellation() async throws {
        let started = expectation(description: "Shared cleanup began")
        let cancelled = expectation(description: "Last waiter cancelled cleanup")
        let cancellationCount = OSAllocatedUnfairLock(initialState: 0)
        let gate = BlockingBootstrapCleanup(
            releaseOnCancellation: false, onStart: { started.fulfill() }, onCancel: {
                cancellationCount.withLock { $0 += 1 }
                cancelled.fulfill()
            }
        )
        let (fixture, runtime) = try makeFixture(representation: .raw, cleanup: gate)
        let first = Task { @MainActor in await runtime.bootstrap() }
        await fulfillment(of: [started], timeout: 5)
        let joined = expectation(description: "Second waiter entered on the main actor")
        let second = Task { @MainActor in
            joined.fulfill()
            await runtime.bootstrap()
        }
        await fulfillment(of: [joined], timeout: 5)
        first.cancel()
        await first.value
        XCTAssertEqual(cancellationCount.withLock { $0 }, 0)
        XCTAssertFalse(runtime.viewModel.automaticSyncRuntimeIsReady)
        XCTAssertEqual(fixture.ownersStarted, 0)
        second.cancel()
        await second.value
        await fulfillment(of: [cancelled], timeout: 5)
        XCTAssertEqual(cancellationCount.withLock { $0 }, 1)
        gate.release()
        await fixture.join(runtime)
        XCTAssertFalse(runtime.viewModel.automaticSyncRuntimeIsReady)
        XCTAssertEqual(fixture.ownersStarted, 0)
        XCTAssertTrue(fixture.reads.isEmpty)
    }

    func testAutomaticMailboxDrainsReadyBacklogAndResumesCollection() async throws {
        let (fixture, runtime) = try makeFixture(representation: .raw)
        await runtime.bootstrap()
        await fixture.join(runtime)
        try await fixture.arm(runtime)
        runtime.viewModel.automaticMailboxPolicy.uptime = { 0 }
        runtime.viewModel.automaticMailboxPolicy.thermalState = { .nominal }
        let items = try await fixture.publishBacklog(count: 18)
        for item in items { try fixture.writeAck(item) }

        runtime.viewModel.runForegroundMailboxReconciliationIfNeeded()
        await fixture.join(runtime)

        let reopened = try FileOutbox(directory: fixture.outbox.directoryURL)
        XCTAssertTrue(try reopened.pendingItems().isEmpty)
        let cursors = try FileSyncCursorStore(fileURL: fixture.root.appendingPathComponent("cursors.json"))
        for index in items.indices {
            XCTAssertEqual(try cursors.cursorValue(
                receiverBindingID: fixture.identity.opaqueBinding,
                sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey,
                cursorKind: "synthetic-quantity-\(index)"
            ), fixture.nextAnchor)
        }
        runtime.runForegroundCatchUpIfNeeded()
        await fixture.join(runtime)
        XCTAssertFalse(fixture.reads.isEmpty)
    }

    func testAutomaticMailboxStopsAtGapAndWakesOnNewACK() async throws {
        let (fixture, runtime) = try makeFixture(representation: .raw)
        await runtime.bootstrap()
        await fixture.join(runtime)
        try await fixture.arm(runtime)
        let items = try await fixture.publishBacklog(count: 4)
        for index in [0, 1, 3] { try fixture.writeAck(items[index]) }
        let model = runtime.viewModel
        model.automaticMailboxPolicy.uptime = { 0 }
        model.automaticMailboxPolicy.thermalState = { .nominal }
        await runtime.handleBackgroundRefresh()
        await fixture.join(runtime)
        XCTAssertEqual(try fixture.outbox.pendingItems(), Array(items.suffix(2)))
        XCTAssertEqual(model.automaticMailboxPolicy.retry?.delay, 5)
        XCTAssertTrue(fixture.reads.isEmpty)
        for index in items.indices {
            XCTAssertEqual(try fixture.cursors.cursorValue(
                receiverBindingID: fixture.identity.opaqueBinding,
                sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey,
                cursorKind: "synthetic-quantity-\(index)"
            ), index < 2 ? fixture.nextAnchor : nil)
        }

        let calls = fixture.deliveryConstructions
        for _ in 0..<3 {
            await runtime.automaticSyncRuntime.runAutomaticSync(reason: .observer(typeCode: "steps"))
        }
        XCTAssertEqual(fixture.deliveryConstructions, calls)
        XCTAssertEqual(try fixture.outbox.pendingItems(), Array(items.suffix(2)))
        XCTAssertTrue(fixture.reads.isEmpty)
        try fixture.writeAck(items[2])
        runtime.runForegroundCatchUpIfNeeded()
        await fixture.join(runtime)
        XCTAssertNil(model.automaticMailboxPolicy.retry)
        XCTAssertTrue(Set(try fixture.outbox.pendingItems().map(\.id)).isDisjoint(with: items.map(\.id)))
        XCTAssertFalse(fixture.reads.isEmpty, "Resume deferred Steps in the same launch opportunity")
    }

    func testAutomaticMailboxThermalDeferralAndFairLimit() async throws {
        let (fixture, runtime) = try makeFixture(representation: .raw)
        await runtime.bootstrap()
        await fixture.join(runtime)
        try await fixture.arm(runtime)
        let items = try await fixture.publishBacklog(count: 6)
        for item in items { try fixture.writeAck(item) }
        let model = runtime.viewModel
        model.automaticMailboxPolicy.uptime = { 0 }
        let pending = try fixture.pending()
        let calls = fixture.deliveryConstructions
        for hot in [ProcessInfo.ThermalState.serious, .critical] {
            model.automaticMailboxPolicy.thermalState = { hot }
            await runtime.automaticSyncRuntime.runAutomaticSync(reason: .scheduledRefresh)
            await fixture.join(runtime)
            XCTAssertEqual(fixture.background.lastSkippedRun?.outcome, .skipped)
            XCTAssertTrue(fixture.background.lastSkippedRun?.summary.contains("thermal pressure") == true)
            XCTAssertEqual(fixture.deliveryConstructions, calls)
            XCTAssertEqual(try fixture.outbox.pendingItems(), items)
            XCTAssertEqual(try fixture.pending(), pending)
            XCTAssertTrue(fixture.reads.isEmpty)
            try fixture.assertOldProgress()
        }
        model.automaticMailboxPolicy.thermalState = { .fair }
        await runtime.automaticSyncRuntime.runAutomaticSync(reason: .scheduledRefresh)
        await fixture.join(runtime)
        XCTAssertEqual(try fixture.outbox.pendingItems(), Array(items.suffix(2)))
        XCTAssertTrue(fixture.reads.isEmpty)
        model.automaticMailboxPolicy.thermalState = { .nominal }
        await runtime.automaticSyncRuntime.runAutomaticSync(reason: .scheduledRefresh)
        await fixture.join(runtime)
        XCTAssertTrue(Set(try fixture.outbox.pendingItems().map(\.id)).isDisjoint(with: items.map(\.id)))
        XCTAssertFalse(fixture.reads.isEmpty)
    }

    func testForegroundMailboxWaitingHeadDoesNotCollectNewData() async throws {
        let (fixture, runtime) = try makeFixture(representation: .raw)
        await runtime.bootstrap()
        await fixture.join(runtime)
        try await fixture.arm(runtime)
        let head = try fixture.enqueueWaitingSteps()
        _ = try await fixture.delivery().publishPendingFIFOHead()
        let before = try fixture.outbox.pendingItems()
        XCTAssertEqual(before.map(\.id), [head.id])
        XCTAssertEqual(before.first?.deliveryState?.phase, .providerObserved)
        let payload = try Data(contentsOf: head.fileURL)
        let pending = try fixture.pending()
        let deliveryCalls = fixture.deliveryConstructions

        runtime.runForegroundCatchUpIfNeeded()
        await fixture.join(runtime)

        XCTAssertGreaterThan(fixture.deliveryConstructions, deliveryCalls)
        XCTAssertTrue(fixture.reads.isEmpty)
        XCTAssertEqual(try fixture.outbox.pendingItems().map(\.id), [head.id])
        XCTAssertEqual(try Data(contentsOf: head.fileURL), payload)
        XCTAssertEqual(try fixture.pending(), pending)
        try fixture.assertOldProgress()
    }

    func testMailboxQuantityDoesNotReplayWhileOlderSameLaneHeadAwaitsACK() async throws {
        #if !HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        throw XCTSkip("Build the App host and test target with HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST.")
        #else
        let fixture = try MailboxLaunchFixture(representation: .raw, enabled: false)
        var quantityReads = 0
        let runtime = try fixture.makeRuntime(
            cleanup: nil,
            automaticSyncEligibleTypeCodesForTesting: ["heart_rate"],
            readAnchoredQuantityChanges: { typeCode, anchor, start, now in
                quantityReads += 1
                XCTAssertEqual(typeCode, "heart_rate")
                XCTAssertNil(anchor)
                XCTAssertNotNil(start, "A cursorless automatic quantity read must remain bounded.")
                return HealthKitAnchoredQuantityChanges(
                    typeCode: typeCode,
                    samples: [HealthKitQuantitySampleSummary(
                        uuid: try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000173")),
                        typeCode: typeCode,
                        start: now.addingTimeInterval(-60),
                        end: now,
                        value: 71
                    )],
                    deletedSamples: [],
                    anchorCursorValue: fixture.nextAnchor,
                    windowStart: now.addingTimeInterval(-60),
                    windowEnd: now
                )
            }
        )
        addTeardownBlock { @MainActor in
            runtime.automaticSyncRuntime.stopAdmission()
            await runtime.automaticSyncRuntime.cancelAndWait()
            await runtime.viewModel.waitForBootstrapAndForegroundWork()
            fixture.removeOwnedStores()
        }
        await runtime.viewModel.bootstrap()
        await fixture.join(runtime)
        XCTAssertTrue(try fixture.outbox.pendingItems().isEmpty)
        quantityReads = 0

        try fixture.background.markPendingObserverTypeCodes(["heart_rate"])
        let queuedGeneration = try fixture.pending()
        let head = try fixture.enqueueWaitingQuantity(
            typeCode: "heart_rate",
            pendingGenerationRetirements: queuedGeneration
        )
        _ = try await fixture.delivery().publishPendingFIFOHead()
        try fixture.background.markPendingObserverTypeCodes(["heart_rate"])
        let newerGeneration = try fixture.pending()
        XCTAssertEqual(newerGeneration["heart_rate"], (queuedGeneration["heart_rate"] ?? 0) + 1)
        let before = try fixture.outbox.pendingItems()
        XCTAssertEqual(before.map(\.id), [head.id])
        XCTAssertEqual(before.first?.deliveryState?.phase, .providerObserved)
        let payload = try Data(contentsOf: head.fileURL)
        let cursorBytes = try Data(contentsOf: fixture.cursors.fileURL)

        runtime.viewModel.requestBackgroundSyncEnabled(true)
        await runtime.viewModel.waitForAutomaticSyncPreferenceWorkForTesting()
        await fixture.join(runtime)

        XCTAssertTrue(runtime.viewModel.backgroundSyncEnabled)
        guard quantityReads == 0 else {
            XCTFail("An older retained cursor range must block replay of the same lane.")
            return
        }
        XCTAssertEqual(try fixture.outbox.pendingItems(), before)
        XCTAssertEqual(try Data(contentsOf: head.fileURL), payload)
        XCTAssertEqual(try Data(contentsOf: fixture.cursors.fileURL), cursorBytes)
        XCTAssertEqual(try fixture.pending(), newerGeneration)
        #endif
    }

    func testMailboxQuantityRechecksSameLaneHoldAfterAutomaticRead() async throws {
        #if !HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        throw XCTSkip("Build the App host and test target with HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST.")
        #else
        let fixture = try MailboxLaunchFixture(representation: .raw, enabled: false)
        var quantityReads = 0
        var foregroundItem: FileOutboxItem?
        var unrelatedItem: FileOutboxItem?
        let runtime = try fixture.makeRuntime(
            cleanup: nil,
            automaticSyncEligibleTypeCodesForTesting: ["heart_rate"],
            readAnchoredQuantityChanges: { typeCode, anchor, start, now in
                quantityReads += 1
                XCTAssertNil(anchor)
                XCTAssertNotNil(start)
                if foregroundItem == nil {
                    try await fixture.acknowledge(try XCTUnwrap(unrelatedItem))
                    foregroundItem = try fixture.enqueueWaitingQuantity(
                        typeCode: typeCode,
                        cursorKind: GenericQuantityForegroundSyncPolicy.cursorKind(for: typeCode),
                        pendingGenerationRetirements: [:]
                    )
                }
                return HealthKitAnchoredQuantityChanges(
                    typeCode: typeCode,
                    samples: [HealthKitQuantitySampleSummary(
                        uuid: try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000174")),
                        typeCode: typeCode, start: now.addingTimeInterval(-60), end: now, value: 72
                    )],
                    deletedSamples: [], anchorCursorValue: fixture.nextAnchor,
                    windowStart: now.addingTimeInterval(-60), windowEnd: now
                )
            }
        )
        addTeardownBlock { @MainActor in
            runtime.automaticSyncRuntime.stopAdmission()
            await runtime.automaticSyncRuntime.cancelAndWait()
            await runtime.viewModel.waitForBootstrapAndForegroundWork()
            fixture.removeOwnedStores()
        }
        await runtime.viewModel.bootstrap()
        await fixture.join(runtime)
        try fixture.background.markPendingObserverTypeCodes(["heart_rate"])
        unrelatedItem = try fixture.enqueueWaitingQuantity(
            typeCode: "basal_energy", pendingGenerationRetirements: [:]
        )
        _ = try await fixture.delivery().publishPendingFIFOHead()
        let pendingBefore = try fixture.pending()
        XCTAssertEqual(try fixture.outbox.pendingItems().count, 1)

        runtime.viewModel.requestBackgroundSyncEnabled(true)
        await runtime.viewModel.waitForAutomaticSyncPreferenceWorkForTesting()
        await fixture.join(runtime)

        XCTAssertEqual(quantityReads, 1)
        let expected = try XCTUnwrap(foregroundItem)
        XCTAssertEqual(try fixture.outbox.pendingItems().map(\.id), [expected.id])
        XCTAssertEqual(try fixture.pending(), pendingBefore)
        XCTAssertTrue(try fixture.outbox.pendingProgressHolds(
            intersecting: ["heart_rate"], receiverIdentity: "synthetic-unrelated-receiver"
        ).cursorCheckpoints.isEmpty)
        XCTAssertEqual(
            try fixture.outbox.pendingProgressHolds(intersecting: ["heart_rate"])
                .cursorCheckpoints.map(\.cursorKind),
            [GenericQuantityForegroundSyncPolicy.cursorKind(for: "heart_rate")]
        )
        #endif
    }

    func testMailboxGroupedQuantityClearsIneligibleGenerationWhileReadBecomesHeld() async throws {
        #if !HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        throw XCTSkip("Build the App host and test target with HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST.")
        #else
        let heldType = "basal_energy"
        let ineligibleType = "distance_walking_running"
        let fixture = try MailboxLaunchFixture(representation: .raw, enabled: false)
        var foregroundItem: FileOutboxItem?
        let runtime = try fixture.makeRuntime(
            cleanup: nil,
            automaticSyncEligibleTypeCodesForTesting: [heldType],
            readAnchoredQuantityChanges: { typeCode, _, _, now in
                if foregroundItem == nil {
                    foregroundItem = try fixture.enqueueWaitingQuantity(
                        typeCode: typeCode,
                        cursorKind: GenericQuantityForegroundSyncPolicy.cursorKind(for: typeCode),
                        pendingGenerationRetirements: [:]
                    )
                }
                return HealthKitAnchoredQuantityChanges(
                    typeCode: typeCode,
                    samples: [HealthKitQuantitySampleSummary(
                        uuid: try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000175")),
                        typeCode: typeCode, start: now.addingTimeInterval(-60), end: now, value: 1
                    )], deletedSamples: [], anchorCursorValue: fixture.nextAnchor,
                    windowStart: now.addingTimeInterval(-60), windowEnd: now
                )
            },
            readDailyActivityAggregatesOverride: { _, _, _, _ in [] }
        )
        addTeardownBlock { @MainActor in
            runtime.automaticSyncRuntime.stopAdmission()
            await runtime.automaticSyncRuntime.cancelAndWait()
            fixture.removeOwnedStores()
        }
        await runtime.viewModel.bootstrap()
        await fixture.join(runtime)
        try fixture.background.markPendingObserverTypeCodes([heldType, ineligibleType])
        let admitted = try fixture.pending()

        runtime.viewModel.requestBackgroundSyncEnabled(true)
        await runtime.viewModel.waitForAutomaticSyncPreferenceWorkForTesting()
        await fixture.join(runtime)

        XCTAssertNotNil(foregroundItem)
        XCTAssertEqual(try fixture.pending(), [heldType: try XCTUnwrap(admitted[heldType])])
        XCTAssertNil(try fixture.cursors.cursorValue(
            receiverBindingID: fixture.identity.opaqueBinding,
            sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey,
            cursorKind: GenericQuantitySyncBatchFactory.automaticAnchoredCursorKind(for: heldType)
        ))
        #endif
    }

    private func runQueue(_ model: HealthBridgeCompanionViewModel, pending: [String: Int]) async throws {
        let jobs = try await model.automaticReadJobs(Array(pending.keys), pending: pending)
        for job in jobs {
            _ = await model.processAutomaticSyncType(job.type, pendingGenerations: pending, daily: job.daily)
        }
    }

    func testMailboxEmptyAutomaticRawReadCannotProjectPastForegroundCheckpoint() async throws {
        #if !HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        throw XCTSkip("Build the App host and test target with HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST.")
        #else
        let fixture = try MailboxLaunchFixture(representation: .raw, enabled: false)
        let type = "basal_energy"
        let cursorKind = GenericQuantitySyncBatchFactory.anchoredCursorKind(for: type)
        let entered = expectation(description: "automatic anchored quantity read")
        let suspension = MailboxLaunchReadSuspension { entered.fulfill() }
        var readAnchors: [String?] = []
        let runtime = try fixture.makeRuntime(
            cleanup: nil,
            automaticSyncEligibleTypeCodesForTesting: [type],
            readAnchoredQuantityChanges: { code, anchor, _, now in
                XCTAssertEqual(code, type)
                readAnchors.append(anchor)
                await fixture.readSuspension?.wait()
                return HealthKitAnchoredQuantityChanges(
                    typeCode: code, samples: [], deletedSamples: [],
                    anchorCursorValue: anchor ?? fixture.nextAnchor,
                    windowStart: now.addingTimeInterval(-60), windowEnd: now
                )
            },
            readDailyActivityAggregatesOverride: { codes, _, end, calendar in
                XCTAssertEqual(codes, [type])
                let today = calendar.startOfDay(for: end)
                let yesterday = try XCTUnwrap(calendar.date(byAdding: .day, value: -1, to: today))
                return [HealthKitDailyActivityAggregate(
                    typeCode: type, dayStart: yesterday, dayEnd: today, value: 1,
                    timeZoneIdentifier: calendar.timeZone.identifier
                )]
            }
        )
        addTeardownBlock { @MainActor in
            suspension.release()
            runtime.automaticSyncRuntime.stopAdmission()
            await runtime.automaticSyncRuntime.cancelAndWait()
            await runtime.viewModel.waitForBootstrapAndForegroundWork()
            fixture.removeOwnedStores()
        }
        await runtime.viewModel.bootstrap()
        await fixture.join(runtime)
        try fixture.background.markPendingObserverTypeCodes([type])
        let generation = try fixture.pending()
        fixture.readSuspension = suspension
        runtime.viewModel.requestBackgroundSyncEnabled(true)
        await fulfillment(of: [entered], timeout: 5)
        XCTAssertEqual(suspension.returnedCount, 0)
        let now = Date()
        let start = now.addingTimeInterval(-60)
        let changes = HealthKitAnchoredQuantityChanges(
            typeCode: type, samples: [HealthKitQuantitySampleSummary(
                uuid: UUID(), typeCode: type, start: start, end: now, value: 1
            )], deletedSamples: [], anchorCursorValue: fixture.nextAnchor, windowStart: start, windowEnd: now
        )
        let raw = try XCTUnwrap(GenericQuantitySyncBatchFactory.makeAnchoredQuantityBatches(
            changes: changes, generatedAt: now, cursorKind: cursorKind
        ).first)
        let cursor = try XCTUnwrap(raw.sync.cursors.first)
        let foreground = try XCTUnwrap(fixture.outbox.enqueueSequence(
            [try HealthBridgeBatchEncoder().encode(raw)], receiverIdentity: fixture.identity.opaqueBinding,
            cursorCheckpoint: FileOutboxCursorCheckpoint(
                receiverIdentity: fixture.identity.opaqueBinding, sourceKey: cursor.sourceKey,
                cursorKind: cursor.cursorKind, cursorValue: cursor.cursorValue, hasRawRecords: true
            )
        ).first)
        fixture.readSuspension = nil
        suspension.release()
        await runtime.viewModel.waitForAutomaticSyncPreferenceWorkForTesting()
        await fixture.join(runtime)

        XCTAssertEqual(readAnchors, [nil])
        XCTAssertEqual(try fixture.outbox.pendingItems().map(\.id), [foreground.id])
        XCTAssertFalse(try fixture.outbox.hasPendingGenerationRetirements(generation))
        XCTAssertEqual(try fixture.pending(), generation)
        _ = try await fixture.delivery().publishPendingFIFOHead()
        try await fixture.acknowledge(foreground)
        XCTAssertTrue(try fixture.outbox.pendingItems().isEmpty)
        XCTAssertEqual(try fixture.pending(), generation)

        try await runQueue(runtime.viewModel, pending: generation)
        XCTAssertEqual(readAnchors, [nil, fixture.nextAnchor])
        let projected = try fixture.outbox.pendingItems()
        XCTAssertEqual(projected.count, 1)
        let item = try XCTUnwrap(projected.first)
        let batch = try JSONDecoder().decode(HealthBridgeBatchV1.self, from: Data(contentsOf: item.fileURL))
        XCTAssertEqual(batch.samples.map { $0.metadata["sample_kind"] }, ["daily_aggregate"])
        XCTAssertTrue(try fixture.outbox.hasPendingGenerationRetirements(generation))
        XCTAssertEqual(try fixture.pending(), generation)
        _ = try await fixture.delivery().publishPendingFIFOHead()
        try await fixture.acknowledge(item)
        XCTAssertTrue(try fixture.pending().isEmpty)
        #endif
    }

    func testMailboxForegroundDailyCheckpointHoldsAutomaticProjectionUntilExactACK() async throws {
        for type in ["basal_energy", "distance_walking_running"] {
            try await assertForegroundDailyCheckpointHolds(automaticType: type)
        }
    }

    private func assertForegroundDailyCheckpointHolds(automaticType type: String) async throws {
        #if !HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        throw XCTSkip("Build the App host and test target with HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST.")
        #else
        let fixture = try MailboxLaunchFixture(representation: .raw, enabled: false)
        let foregroundType = "basal_energy"
        let entered = expectation(description: "automatic anchored read suspended")
        let suspension = MailboxLaunchReadSuspension { entered.fulfill() }
        var rawReads = 0
        var statisticsStarts: [Date] = []
        let runtime = try fixture.makeRuntime(
            cleanup: nil, authorizationOverride: { XCTAssertEqual($0, [foregroundType]) },
            automaticSyncEligibleTypeCodesForTesting: [type],
            readAnchoredQuantityChanges: { code, anchor, _, now in
                XCTAssertEqual(code, type)
                rawReads += 1
                await fixture.readSuspension?.wait()
                return HealthKitAnchoredQuantityChanges(
                    typeCode: code, samples: [], deletedSamples: [], anchorCursorValue: anchor ?? fixture.nextAnchor,
                    windowStart: now.addingTimeInterval(-60), windowEnd: now
                )
            },
            readDailyActivityAggregatesOverride: { codes, start, end, calendar in
                let expectedType = statisticsStarts.isEmpty ? foregroundType : type
                XCTAssertEqual(codes, [expectedType])
                statisticsStarts.append(start)
                return try fixture.completedDailyTotal(for: expectedType, end: end, calendar: calendar)
            }
        )
        addTeardownBlock { @MainActor in
            suspension.release()
            runtime.automaticSyncRuntime.stopAdmission()
            await runtime.automaticSyncRuntime.cancelAndWait()
            await runtime.viewModel.waitForBootstrapAndForegroundWork()
            fixture.removeOwnedStores()
        }
        let model = runtime.viewModel
        try fixture.cursors.savePackedAnchors([.init(
            receiverIdentity: fixture.identity.opaqueBinding, sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey,
            cursorKind: GenericQuantitySyncBatchFactory.automaticAnchoredCursorKind(for: type),
            cursorValue: fixture.previousAnchor, hasRawRecords: true
        )])
        func dailyCursor() throws -> String? {
            try fixture.cursors.cursorValue(receiverBindingID: fixture.identity.opaqueBinding,
                                           sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey,
                                           cursorKind: DailyActivityAggregateSyncPolicy.cursorKind)
        }
        await model.bootstrap()
        await fixture.join(runtime)
        try fixture.background.markPendingObserverTypeCodes([type])
        let generation = try fixture.pending()
        fixture.readSuspension = suspension
        model.requestBackgroundSyncEnabled(true)
        await fulfillment(of: [entered], timeout: 5)
        XCTAssertEqual(suspension.returnedCount, 0)
        let collected = await model.syncDailyActivityAggregates(typeCodes: [foregroundType])
        XCTAssertTrue(collected)
        let foreground = try XCTUnwrap(fixture.outbox.pendingItems().first)
        let checkpoint = try XCTUnwrap(fixture.outbox.pendingCursorCheckpoints().first)
        XCTAssertEqual(checkpoint.cursorKind, DailyActivityAggregateSyncPolicy.cursorKind)
        XCTAssertNotEqual(checkpoint.cursorValue, fixture.previousDailyCursor)
        fixture.readSuspension = nil
        suspension.release()
        await model.waitForAutomaticSyncPreferenceWorkForTesting()
        await fixture.join(runtime)
        try await runQueue(model, pending: generation)

        XCTAssertEqual(rawReads, 1)
        XCTAssertEqual(statisticsStarts.count, 1)
        XCTAssertEqual(try fixture.outbox.pendingItems().map(\.id), [foreground.id])
        XCTAssertFalse(try fixture.outbox.hasPendingGenerationRetirements(generation))
        XCTAssertEqual(try fixture.pending(), generation)
        XCTAssertEqual(try dailyCursor(), fixture.previousDailyCursor)
        _ = try await fixture.delivery().deliverPending()
        try await fixture.acknowledge(foreground)
        XCTAssertEqual(try dailyCursor(), checkpoint.cursorValue)
        XCTAssertEqual(try fixture.pending(), generation)

        try await runQueue(model, pending: generation)
        let finalizedEnd = try XCTUnwrap(HealthBridgeUTCFormatter.date(from: checkpoint.cursorValue))
        let resumedStart = Calendar.current.startOfDay(for: finalizedEnd.addingTimeInterval(-3 * 86_400))
        XCTAssertEqual(rawReads, 2)
        XCTAssertEqual(statisticsStarts.count, 2)
        XCTAssertEqual(statisticsStarts.last, resumedStart)
        XCTAssertNotEqual(statisticsStarts.first, resumedStart)
        let projection = try XCTUnwrap(fixture.outbox.pendingItems().first)
        XCTAssertTrue(try fixture.outbox.hasPendingGenerationRetirements(generation))
        XCTAssertEqual(try fixture.pending(), generation)
        _ = try await fixture.delivery().deliverPending()
        try await fixture.acknowledge(projection)
        XCTAssertTrue(try fixture.pending().isEmpty)
        #endif
    }

    func testMailboxForegroundDrainCannotPublishAutomaticDailyProjectionBeforeRawACK() async throws {
        #if !HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        throw XCTSkip("Build the App host and test target with HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST.")
        #else
        let fixture = try MailboxLaunchFixture(representation: .raw, enabled: false)
        let type = "basal_energy"
        let laterAnchor = try HealthKitAnchorCursorCodec.encode(HKQueryAnchor(fromValue: 43))
        let finalAnchor = try HealthKitAnchorCursorCodec.encode(HKQueryAnchor(fromValue: 44))
        var readAnchors: [String?] = []
        var statisticsReads = 0
        var unrelatedHead: FileOutboxItem?
        let runtime = try fixture.makeRuntime(
            cleanup: nil, automaticSyncEligibleTypeCodesForTesting: [type],
            readAnchoredQuantityChanges: { code, anchor, _, now in
                XCTAssertEqual(code, type)
                readAnchors.append(anchor)
                if let head = unrelatedHead {
                    try await fixture.acknowledge(head)
                    unrelatedHead = nil
                }
                let start = now.addingTimeInterval(-60)
                if statisticsReads == 1 || statisticsReads == 4 {
                    return HealthKitAnchoredQuantityChanges(
                        typeCode: code, samples: [], deletedSamples: [], anchorCursorValue: try XCTUnwrap(anchor),
                        windowStart: start, windowEnd: now
                    )
                }
                let samples = [HealthKitQuantitySampleSummary(
                    uuid: UUID(), typeCode: code, start: start, end: now, value: 1
                )]
                return HealthKitAnchoredQuantityChanges(
                    typeCode: code, samples: samples, deletedSamples: [],
                    anchorCursorValue: anchor == nil ? fixture.nextAnchor : (anchor == laterAnchor ? finalAnchor : laterAnchor),
                    windowStart: start, windowEnd: now
                )
            },
            readDailyActivityAggregatesOverride: { codes, _, end, calendar in
                XCTAssertEqual(codes, [type])
                statisticsReads += 1
                if statisticsReads <= 2 || statisticsReads == 4 { throw CocoaError(.fileReadUnknown) }
                return try fixture.completedDailyTotal(for: type, end: end, calendar: calendar)
            }
        )
        addTeardownBlock { @MainActor in
            runtime.automaticSyncRuntime.stopAdmission()
            await runtime.automaticSyncRuntime.cancelAndWait()
            await runtime.viewModel.waitForBootstrapAndForegroundWork()
            fixture.removeOwnedStores()
        }
        let model = runtime.viewModel
        let rawKind = GenericQuantitySyncBatchFactory.automaticAnchoredCursorKind(for: type)
        func reopenedTurn() throws -> MailboxDailyProjectionTurn? {
            try FileOutbox(directory: fixture.outbox.directoryURL).mailboxDailyProjectionTurn(
                typeCode: type, receiverIdentity: fixture.identity.opaqueBinding,
                connectionGeneration: fixture.settings.receiverSettingsGenerationToken
            )
        }
        func rawCursor() throws -> String? {
            try fixture.cursors.cursorValue(receiverBindingID: fixture.identity.opaqueBinding,
                                           sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey, cursorKind: rawKind)
        }
        await model.bootstrap()
        await fixture.join(runtime)
        unrelatedHead = try fixture.enqueueWaitingQuantity(typeCode: "heart_rate", pendingGenerationRetirements: [:])
        _ = try await fixture.delivery().publishPendingFIFOHead()
        let deliveries = try XCTUnwrap(fixture.locator.lanes[.deliveries])
        func publishedNames() throws -> Set<String> {
            Set(try FileManager.default.contentsOfDirectory(atPath: deliveries.path)
                .filter { $0.hasSuffix("." + MailboxArtifactKindV1.delivery.rawValue) })
        }
        let priorNames = try publishedNames()
        try fixture.background.markPendingObserverTypeCodes([type])
        let generation = try fixture.pending()
        model.requestBackgroundSyncEnabled(true)
        await model.waitForAutomaticSyncPreferenceWorkForTesting()
        await fixture.join(runtime)

        _ = try await fixture.delivery().deliverPending()
        let items = try fixture.outbox.pendingItems()
        let raw = try XCTUnwrap(items.first)
        let rawBatch = try JSONDecoder().decode(HealthBridgeBatchV1.self, from: Data(contentsOf: raw.fileURL))
        XCTAssertEqual(rawBatch.samples.map { $0.metadata["sample_kind"] }, ["raw_quantity"])
        let rawEnvelope = try fixture.components().transport.finalizedEnvelopeID(itemID: raw.id)
        let rawName = try MailboxLayoutV1.finalFileName(identifier: rawEnvelope.hexV1, kind: .delivery)
        XCTAssertEqual(try publishedNames().subtracting(priorNames), [rawName])
        XCTAssertEqual(items.map(\.id), [raw.id])
        try await runQueue(model, pending: generation)
        XCTAssertEqual(readAnchors, [nil])
        XCTAssertEqual(statisticsReads, 0)
        XCTAssertEqual(try fixture.outbox.pendingItems().map(\.id), [raw.id])
        XCTAssertFalse(try fixture.outbox.hasPendingGenerationRetirements(generation))
        XCTAssertEqual(try fixture.pending(), generation)
        XCTAssertNil(try rawCursor())
        XCTAssertNil(try reopenedTurn())

        try await fixture.acknowledge(raw)
        XCTAssertTrue(try fixture.outbox.pendingItems().isEmpty)
        XCTAssertEqual(try rawCursor(), fixture.nextAnchor)
        let turn = try XCTUnwrap(reopenedTurn())
        XCTAssertEqual(turn.rawItemID, raw.id)
        XCTAssertEqual(turn.observerGeneration, generation[type])
        XCTAssertEqual(try fixture.pending(), generation)
        try await runQueue(model, pending: generation)
        XCTAssertEqual(readAnchors, [nil])
        XCTAssertEqual(statisticsReads, 1)
        // An independent raw read must preserve the unconsumed ACK on no change.
        _ = await model.processAutomaticSyncType(type, pendingGenerations: generation)
        XCTAssertEqual(readAnchors, [nil, fixture.nextAnchor])
        XCTAssertTrue(try fixture.outbox.pendingItems().isEmpty)
        XCTAssertEqual(try reopenedTurn(), turn)
        XCTAssertEqual(try fixture.pending(), generation)
        try await runQueue(model, pending: generation)
        XCTAssertEqual(statisticsReads, 2)
        _ = await model.processAutomaticSyncType(type, pendingGenerations: generation)
        let fallbackReads: [String?] = [nil, fixture.nextAnchor, fixture.nextAnchor]
        XCTAssertEqual(readAnchors, fallbackReads)
        XCTAssertEqual(statisticsReads, 2)
        _ = try await fixture.delivery().deliverPending()
        let fallbackItems = try fixture.outbox.pendingItems()
        XCTAssertEqual(fallbackItems.count, 1)
        let fallbackRaw = try XCTUnwrap(fallbackItems.first)
        let fallbackBatch = try JSONDecoder().decode(HealthBridgeBatchV1.self, from: Data(contentsOf: fallbackRaw.fileURL))
        XCTAssertEqual(fallbackBatch.samples.map { $0.metadata["sample_kind"] }, ["raw_quantity"])
        XCTAssertEqual(fallbackBatch.sync.cursors.first { $0.cursorKind == rawKind }?.cursorValue, laterAnchor)
        try await runQueue(model, pending: generation)
        XCTAssertEqual(readAnchors, fallbackReads)
        XCTAssertEqual(statisticsReads, 2)
        XCTAssertEqual(try fixture.outbox.pendingItems().map(\.id), [fallbackRaw.id])
        XCTAssertEqual(try rawCursor(), fixture.nextAnchor)
        XCTAssertEqual(try reopenedTurn(), turn)
        XCTAssertFalse(try fixture.outbox.hasPendingGenerationRetirements(generation))
        try await fixture.acknowledge(fallbackRaw)
        let replacement = try XCTUnwrap(reopenedTurn())
        XCTAssertEqual(replacement.rawItemID, fallbackRaw.id)
        XCTAssertEqual(try rawCursor(), laterAnchor)
        XCTAssertEqual(try fixture.pending(), generation)

        try await runQueue(model, pending: generation)
        XCTAssertEqual(readAnchors, fallbackReads)
        XCTAssertEqual(statisticsReads, 3)
        _ = try await fixture.delivery().deliverPending()
        let projectedItems = try fixture.outbox.pendingItems()
        XCTAssertEqual(projectedItems.count, 1)
        let projection = try XCTUnwrap(projectedItems.first)
        let daily = try JSONDecoder().decode(HealthBridgeBatchV1.self, from: Data(contentsOf: projection.fileURL))
        XCTAssertEqual(daily.samples.map { $0.metadata["sample_kind"] }, ["daily_aggregate"])
        XCTAssertEqual(projection.deliveryState?.phase, .providerObserved)
        XCTAssertTrue(try fixture.outbox.hasPendingGenerationRetirements(generation))
        XCTAssertEqual(try fixture.pending(), generation)
        try await runQueue(model, pending: generation)
        XCTAssertEqual(readAnchors, fallbackReads)
        XCTAssertEqual(statisticsReads, 3)
        XCTAssertEqual(try fixture.outbox.pendingItems().map(\.id), [projection.id])
        XCTAssertEqual(try reopenedTurn(), replacement)
        try await fixture.acknowledge(projection)
        XCTAssertNil(try reopenedTurn())
        XCTAssertTrue(try fixture.pending().isEmpty)
        try fixture.background.markPendingObserverTypeCodes([type])
        _ = await model.processAutomaticSyncType(type, pendingGenerations: try fixture.pending())
        XCTAssertEqual(readAnchors, fallbackReads + [laterAnchor])
        XCTAssertEqual(statisticsReads, 3)
        let laterItems = try fixture.outbox.pendingItems()
        XCTAssertEqual(laterItems.count, 1)
        let laterRaw = try XCTUnwrap(laterItems.first)
        let laterBatch = try JSONDecoder().decode(HealthBridgeBatchV1.self, from: Data(contentsOf: laterRaw.fileURL))
        XCTAssertEqual(laterBatch.samples.map { $0.metadata["sample_kind"] }, ["raw_quantity"])
        XCTAssertEqual(laterBatch.sync.cursors.first { $0.cursorKind == rawKind }?.cursorValue, finalAnchor)

        // A failed projection followed by a newer no-change read still belongs to the old receipt.
        _ = try await fixture.delivery().deliverPending()
        try await fixture.acknowledge(laterRaw)
        let original = try fixture.pending()
        await runtime.automaticSyncRuntime.runAutomaticSync(reason: .scheduledRefresh)
        XCTAssertEqual(statisticsReads, 4)
        try fixture.background.markPendingObserverTypeCodes([type])
        let newer = try fixture.pending()
        await runtime.automaticSyncRuntime.runAutomaticSync(reason: .scheduledRefresh)
        XCTAssertEqual(readAnchors.last, finalAnchor)
        XCTAssertEqual(statisticsReads, 5)
        XCTAssertTrue(try fixture.outbox.hasPendingGenerationRetirements(original))
        XCTAssertFalse(try fixture.outbox.hasPendingGenerationRetirements(newer))
        let repair = try XCTUnwrap(fixture.outbox.pendingItems().first)
        try await fixture.acknowledge(repair)
        XCTAssertEqual(try fixture.pending(), newer)
        #endif
    }

    func testMailboxCursorOnlyWorkoutHoldsAutomaticReadUntilExactACK() async throws {
        #if !HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        throw XCTSkip("Build the App host and test target with HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST.")
        #else
        let fixture = try MailboxLaunchFixture(representation: .raw, enabled: false)
        let type = HealthBridgeHealthType.workouts.typeCode
        let binding = fixture.identity.opaqueBinding
        let source = HealthBridgeAppleHealthSource.phone.sourceKey
        let kind = WorkoutSyncBatchFactory.anchoredCursorKind
        try fixture.cursors.saveCursorValue(fixture.previousAnchor, receiverBindingID: binding,
                                            sourceKey: source, cursorKind: kind)
        fixture.proofs.markUploadedRecords(lane: .workouts, receiverBindingID: binding)
        var readAnchors: [String?] = []
        let runtime = try fixture.makeRuntime(
            cleanup: nil, authorizationOverride: { XCTAssertEqual($0, [type]) },
            automaticSyncEligibleTypeCodesForTesting: [type],
            readAnchoredWorkoutChanges: { anchor, _, now in
                readAnchors.append(anchor)
                return HealthKitAnchoredWorkoutChanges(
                    workouts: [], deletedWorkouts: [], anchorCursorValue: fixture.nextAnchor,
                    windowStart: now.addingTimeInterval(-60), windowEnd: now
                )
            },
            readWorkoutHistory: { _, _ in [] }
        )
        addTeardownBlock { @MainActor in
            runtime.automaticSyncRuntime.stopAdmission()
            await runtime.automaticSyncRuntime.cancelAndWait()
            await runtime.viewModel.waitForBootstrapAndForegroundWork()
            fixture.removeOwnedStores()
        }
        await runtime.viewModel.bootstrap()
        await fixture.join(runtime)
        _ = await runtime.viewModel.syncAnchoredWorkoutChanges()
        let foreground = try XCTUnwrap(fixture.outbox.pendingItems().first)
        let batch = try JSONDecoder().decode(HealthBridgeBatchV1.self, from: Data(contentsOf: foreground.fileURL))
        XCTAssertTrue(batch.workouts.isEmpty && batch.deletedRecords.isEmpty)
        XCTAssertEqual(batch.sync.cursors.map(\.cursorKind), [kind])
        _ = try await fixture.delivery().publishPendingFIFOHead()
        try fixture.background.markPendingObserverTypeCodes([type])
        let generation = try fixture.pending()
        XCTAssertFalse(try fixture.outbox.hasPendingGenerationRetirements(generation))

        runtime.viewModel.requestBackgroundSyncEnabled(true)
        await runtime.viewModel.waitForAutomaticSyncPreferenceWorkForTesting()
        await fixture.join(runtime)
        let held = await runtime.viewModel.processAutomaticSyncType(type, pendingGenerations: generation)
        XCTAssertEqual(held, .deferredCovering(generation))
        XCTAssertEqual(readAnchors, [fixture.previousAnchor])
        XCTAssertEqual(try fixture.outbox.pendingItems().map(\.id), [foreground.id])
        XCTAssertEqual(try fixture.cursors.cursorValue(receiverBindingID: binding, sourceKey: source,
                                                      cursorKind: kind), fixture.previousAnchor)
        XCTAssertEqual(try fixture.pending(), generation)

        try await fixture.acknowledge(foreground)
        XCTAssertTrue(try fixture.outbox.pendingItems().isEmpty)
        XCTAssertEqual(try fixture.pending(), generation)
        _ = await runtime.viewModel.processAutomaticSyncType(type, pendingGenerations: generation)
        XCTAssertEqual(readAnchors, [fixture.previousAnchor, fixture.nextAnchor])
        XCTAssertTrue(try fixture.outbox.pendingItems().isEmpty)
        #endif
    }

    func testMailboxCursorOnlyQuantityHoldsLaneUntilExactACK() async throws {
        #if !HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        throw XCTSkip("Build the App host and test target with HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST.")
        #else
        let fixture = try MailboxLaunchFixture(representation: .raw, enabled: false)
        var quantityReads = 0
        let expectResumedFromFinalizedCursor = MainActorBox(false)
        let runtime = try fixture.makeRuntime(
            cleanup: nil,
            automaticSyncEligibleTypeCodesForTesting: ["basal_energy"],
            readAnchoredQuantityChanges: { typeCode, anchor, start, now in
                quantityReads += 1
                XCTAssertEqual(typeCode, "basal_energy")
                if expectResumedFromFinalizedCursor.value {
                    XCTAssertEqual(anchor, fixture.nextAnchor)
                    XCTAssertNil(start)
                } else {
                    XCTAssertNil(anchor)
                    XCTAssertNotNil(start)
                }
                return HealthKitAnchoredQuantityChanges(
                    typeCode: typeCode,
                    samples: [HealthKitQuantitySampleSummary(
                        uuid: try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000176")),
                        typeCode: typeCode,
                        start: now.addingTimeInterval(-60),
                        end: now,
                        value: 1
                    )],
                    deletedSamples: [],
                    anchorCursorValue: fixture.nextAnchor,
                    windowStart: now.addingTimeInterval(-60),
                    windowEnd: now
                )
            },
            readDailyActivityAggregatesOverride: { typeCodes, _, _, _ in
                XCTAssertEqual(typeCodes, ["basal_energy"])
                return []
            }
        )
        addTeardownBlock { @MainActor in
            runtime.automaticSyncRuntime.stopAdmission()
            await runtime.automaticSyncRuntime.cancelAndWait()
            await runtime.viewModel.waitForBootstrapAndForegroundWork()
            fixture.removeOwnedStores()
        }
        await runtime.viewModel.bootstrap()
        await fixture.join(runtime)
        XCTAssertTrue(try fixture.outbox.pendingItems().isEmpty)
        quantityReads = 0

        let unrelatedHead = try fixture.enqueueWaitingQuantity(
            typeCode: "heart_rate",
            pendingGenerationRetirements: [:]
        )
        let heldItem = try fixture.enqueueWaitingQuantity(
            typeCode: "basal_energy",
            cursorKind: GenericQuantitySyncBatchFactory.anchoredCursorKind(for: "basal_energy"),
            pendingGenerationRetirements: [:]
        )
        _ = try await fixture.delivery().publishPendingFIFOHead()
        try fixture.background.markPendingObserverTypeCodes(["basal_energy"])
        let newerGeneration = try fixture.pending()
        let before = try fixture.outbox.pendingItems()
        XCTAssertEqual(before.map(\.id), [unrelatedHead.id, heldItem.id])
        XCTAssertEqual(before.first?.deliveryState?.phase, .providerObserved)
        let payload = try Data(contentsOf: heldItem.fileURL)
        let cursorBytes = try Data(contentsOf: fixture.cursors.fileURL)

        runtime.viewModel.requestBackgroundSyncEnabled(true)
        await runtime.viewModel.waitForAutomaticSyncPreferenceWorkForTesting()
        await fixture.join(runtime)

        XCTAssertTrue(runtime.viewModel.backgroundSyncEnabled)
        guard quantityReads == 0 else {
            XCTFail("A retained cursor checkpoint must hold its quantity lane until exact ACK.")
            return
        }
        XCTAssertEqual(try fixture.outbox.pendingItems(), before)
        XCTAssertEqual(try Data(contentsOf: heldItem.fileURL), payload)
        XCTAssertEqual(try Data(contentsOf: fixture.cursors.fileURL), cursorBytes)
        XCTAssertEqual(try fixture.pending(), newerGeneration)

        try await fixture.acknowledge(unrelatedHead)
        _ = try await fixture.delivery().publishPendingFIFOHead()
        XCTAssertEqual(
            try fixture.outbox.pendingItems().first?.deliveryState?.phase,
            .providerObserved
        )
        try await fixture.acknowledge(heldItem)
        XCTAssertTrue(try fixture.outbox.pendingItems().isEmpty)
        XCTAssertEqual(try fixture.cursors.cursorValue(
            receiverBindingID: fixture.identity.opaqueBinding,
            sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey,
            cursorKind: GenericQuantitySyncBatchFactory.anchoredCursorKind(for: "basal_energy")
        ), fixture.nextAnchor)
        XCTAssertEqual(try fixture.pending(), newerGeneration)

        expectResumedFromFinalizedCursor.value = true
        let resumed = await runtime.viewModel.processAutomaticSyncType(
            "basal_energy",
            pendingGenerations: newerGeneration
        )

        XCTAssertEqual(quantityReads, 1)
        XCTAssertEqual(
            resumed,
            .payloadEnqueuedCovering(newerGeneration)
        )
        XCTAssertFalse(try fixture.outbox.pendingItems().isEmpty)
        XCTAssertEqual(try fixture.pending(), newerGeneration)
        #endif
    }

    func testMailboxHeldDailyTypeLeavesIndependentDailyTypeProcessable() async throws {
        #if !HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        throw XCTSkip("Build the App host and test target with HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST.")
        #else
        let heldTypeCode = "basal_energy"
        let independentTypeCode = "distance_walking_running"
        let fixture = try MailboxLaunchFixture(representation: .raw, enabled: false)
        var quantityReads: [String] = []
        let runtime = try fixture.makeRuntime(
            cleanup: nil,
            automaticSyncEligibleTypeCodesForTesting: [heldTypeCode, independentTypeCode],
            readAnchoredQuantityChanges: { typeCode, anchor, start, now in
                quantityReads.append(typeCode)
                XCTAssertEqual(typeCode, independentTypeCode)
                XCTAssertNil(anchor)
                XCTAssertNotNil(start)
                return HealthKitAnchoredQuantityChanges(
                    typeCode: typeCode,
                    samples: [HealthKitQuantitySampleSummary(
                        uuid: try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000174")),
                        typeCode: typeCode,
                        start: now.addingTimeInterval(-60),
                        end: now,
                        value: 1
                    )],
                    deletedSamples: [],
                    anchorCursorValue: fixture.nextAnchor,
                    windowStart: now.addingTimeInterval(-60),
                    windowEnd: now
                )
            },
            readDailyActivityAggregatesOverride: { typeCodes, _, _, _ in
                XCTAssertEqual(typeCodes, [independentTypeCode])
                return []
            }
        )
        addTeardownBlock { @MainActor in
            runtime.automaticSyncRuntime.stopAdmission()
            await runtime.automaticSyncRuntime.cancelAndWait()
            await runtime.viewModel.waitForBootstrapAndForegroundWork()
            fixture.removeOwnedStores()
        }
        await runtime.viewModel.bootstrap()
        await fixture.join(runtime)
        XCTAssertTrue(try fixture.outbox.pendingItems().isEmpty)
        quantityReads.removeAll()

        try fixture.background.markPendingObserverTypeCodes([heldTypeCode])
        let heldGeneration = try fixture.pending()
        let head = try fixture.enqueueWaitingQuantity(
            typeCode: heldTypeCode,
            pendingGenerationRetirements: heldGeneration
        )
        _ = try await fixture.delivery().publishPendingFIFOHead()
        try fixture.background.markPendingObserverTypeCodes([heldTypeCode, independentTypeCode])
        let newerGenerations = try fixture.pending()
        let headPayload = try Data(contentsOf: head.fileURL)
        let eligibleTypeCodes = [heldTypeCode, independentTypeCode]
        try fixture.background.recordAttempt(AutomaticReadJob(heldTypeCode),
            in: eligibleTypeCodes
        )
        XCTAssertEqual(
            fixture.background.automaticSyncTypeCodesInContinuationOrder(eligibleTypeCodes).first,
            independentTypeCode
        )

        runtime.viewModel.requestBackgroundSyncEnabled(true)
        await runtime.viewModel.waitForAutomaticSyncPreferenceWorkForTesting()
        await fixture.join(runtime)

        XCTAssertTrue(runtime.viewModel.backgroundSyncEnabled)
        XCTAssertEqual(quantityReads, [independentTypeCode])
        let after = try fixture.outbox.pendingItems()
        XCTAssertGreaterThan(after.count, 1)
        XCTAssertEqual(after.first?.id, head.id)
        XCTAssertEqual(try Data(contentsOf: head.fileURL), headPayload)
        XCTAssertEqual(try fixture.pending(), newerGenerations)
        #endif
    }

    func testMailboxRuntimeIneligibleHeldDailyGenerationSurvivesEligibleSiblingPayload() async throws {
        #if !HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        throw XCTSkip("Build the App host and test target with HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST.")
        #else
        let heldTypeCode = "basal_energy"
        let independentTypeCode = "distance_walking_running"
        let fixture = try MailboxLaunchFixture(representation: .raw, enabled: false)
        var quantityReads: [String] = []
        let runtime = try fixture.makeRuntime(
            cleanup: nil,
            automaticSyncEligibleTypeCodesForTesting: [independentTypeCode],
            readAnchoredQuantityChanges: { typeCode, anchor, start, now in
                quantityReads.append(typeCode)
                XCTAssertEqual(typeCode, independentTypeCode)
                XCTAssertEqual(anchor, fixture.previousAnchor)
                XCTAssertNil(start)
                return HealthKitAnchoredQuantityChanges(
                    typeCode: typeCode,
                    samples: [],
                    deletedSamples: [],
                    anchorCursorValue: fixture.previousAnchor,
                    windowStart: now,
                    windowEnd: now
                )
            },
            readDailyActivityAggregatesOverride: { typeCodes, _, _, _ in
                XCTAssertEqual(typeCodes, [independentTypeCode])
                return []
            }
        )
        addTeardownBlock { @MainActor in
            runtime.automaticSyncRuntime.stopAdmission()
            await runtime.automaticSyncRuntime.cancelAndWait()
            await runtime.viewModel.waitForBootstrapAndForegroundWork()
            fixture.removeOwnedStores()
        }
        await runtime.viewModel.bootstrap()
        await fixture.join(runtime)
        XCTAssertTrue(try fixture.outbox.pendingItems().isEmpty)
        try fixture.cursors.savePackedAnchors([.init(
            receiverIdentity: fixture.identity.opaqueBinding, sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey,
            cursorKind: GenericQuantitySyncBatchFactory.automaticAnchoredCursorKind(for: independentTypeCode),
            cursorValue: fixture.previousAnchor, hasRawRecords: true
        )])
        quantityReads.removeAll()

        try fixture.background.markPendingObserverTypeCodes([heldTypeCode])
        let heldGeneration = try fixture.pending()
        let head = try fixture.enqueueWaitingQuantity(
            typeCode: heldTypeCode,
            pendingGenerationRetirements: heldGeneration
        )
        _ = try await fixture.delivery().publishPendingFIFOHead()
        try fixture.background.markPendingObserverTypeCodes([heldTypeCode, independentTypeCode])
        let newerGenerations = try fixture.pending()
        let headPayload = try Data(contentsOf: head.fileURL)
        let eligibleTypeCodes = [heldTypeCode, independentTypeCode]
        try fixture.background.recordAttempt(AutomaticReadJob(heldTypeCode),
            in: eligibleTypeCodes
        )
        XCTAssertEqual(
            fixture.background.automaticSyncTypeCodesInContinuationOrder(eligibleTypeCodes).first,
            independentTypeCode
        )

        runtime.viewModel.requestBackgroundSyncEnabled(true)
        await runtime.viewModel.waitForAutomaticSyncPreferenceWorkForTesting()
        await fixture.join(runtime)

        XCTAssertTrue(runtime.viewModel.backgroundSyncEnabled)
        XCTAssertEqual(quantityReads, [independentTypeCode])
        let after = try fixture.outbox.pendingItems()
        XCTAssertGreaterThan(after.count, 1)
        XCTAssertEqual(after.first?.id, head.id)
        XCTAssertEqual(try Data(contentsOf: head.fileURL), headPayload)
        XCTAssertEqual(try fixture.pending(), newerGenerations)
        #endif
    }

    private func checkStepsReceiptAlongsideRecurringHeartRate() async throws {
        let fixture = try MailboxLaunchFixture(representation: .raw, enabled: false)
        let heart = "heart_rate"
        let types = [heart, "steps"]
        var heartReads = 0
        let runtime = try fixture.makeRuntime(cleanup: nil, automaticSyncEligibleTypeCodesForTesting: types,
            readAnchoredQuantityChanges: { type, _, _, now in
                XCTAssertEqual(type, heart)
                heartReads += 1
                let next = try HealthKitAnchorCursorCodec.encode(HKQueryAnchor(fromValue: 100 + heartReads))
                return .init(typeCode: type, samples: [
                    .init(uuid: UUID(), typeCode: type, start: now, end: now, value: 72)
                ], deletedSamples: [], anchorCursorValue: next, windowStart: now, windowEnd: now)
            })
        addTeardownBlock { @MainActor in
            runtime.automaticSyncRuntime.stopAdmission()
            await runtime.automaticSyncRuntime.cancelAndWait()
            await fixture.join(runtime)
            fixture.removeOwnedStores()
        }
        await runtime.viewModel.bootstrap()
        await fixture.join(runtime)
        try fixture.cursors.savePackedAnchors([.init(
            receiverIdentity: fixture.identity.opaqueBinding, sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey,
            cursorKind: GenericQuantitySyncBatchFactory.automaticAnchoredCursorKind(for: heart),
            cursorValue: fixture.previousAnchor, hasRawRecords: true
        )])
        fixture.background.noteSuccessfulCheck(for: [heart])
        fixture.offerData = true
        try fixture.background.markPendingObserverTypeCodes(["steps"])
        runtime.viewModel.requestBackgroundSyncEnabled(true)
        await runtime.viewModel.waitForAutomaticSyncPreferenceWorkForTesting()
        await fixture.join(runtime)
        XCTAssertEqual(fixture.reads, ["raw"])
        let raw = try XCTUnwrap(fixture.outbox.pendingItems().first)
        try await fixture.acknowledge(raw)
        let pending = try fixture.pending()
        var repaired = false
        for _ in 0..<2 {
            XCTAssertTrue(try fixture.outbox.pendingItems().isEmpty)
            try fixture.background.markPendingObserverTypeCodes([heart])
            await runtime.automaticSyncRuntime.runAutomaticSync(reason: .scheduledRefresh)
            await fixture.join(runtime)
            _ = try await fixture.delivery().deliverPending()
            for item in try fixture.outbox.pendingItems() {
                let batch = try JSONDecoder().decode(HealthBridgeBatchV1.self, from: Data(contentsOf: item.fileURL))
                try await fixture.acknowledge(item)
                if batch.samples.contains(where: { $0.typeCode == "steps" && $0.metadata["sample_kind"] == "daily_aggregate" }) {
                    repaired = true
                }
            }
            if repaired { break }
        }
        XCTAssertTrue(repaired)
        XCTAssertEqual(fixture.reads, ["raw", "daily"])
        XCTAssertGreaterThan(heartReads, 0)
        XCTAssertEqual(try fixture.pending(), pending, "A receipt-only projection cannot retire unread raw changes.")
    }

    func testMailboxWaitingStepsHeadDefersStepsWithoutStoppingIndependentQuantityLane() async throws {
        #if !HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        throw XCTSkip("Build the App host and test target with HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST.")
        #else
        try await checkStepsReceiptAlongsideRecurringHeartRate()
        let fixture = try MailboxLaunchFixture(representation: .raw, enabled: false)
        var quantityReads = 0
        let runtime = try fixture.makeRuntime(
            cleanup: nil,
            automaticSyncEligibleTypeCodesForTesting: ["heart_rate", "steps"],
            readAnchoredQuantityChanges: { typeCode, anchor, start, now in
                quantityReads += 1
                XCTAssertEqual(typeCode, "heart_rate")
                XCTAssertNil(anchor)
                XCTAssertNotNil(start)
                return HealthKitAnchoredQuantityChanges(
                    typeCode: typeCode,
                    samples: [HealthKitQuantitySampleSummary(
                        uuid: try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000175")),
                        typeCode: typeCode,
                        start: now.addingTimeInterval(-60),
                        end: now,
                        value: 72
                    )],
                    deletedSamples: [],
                    anchorCursorValue: fixture.nextAnchor,
                    windowStart: now.addingTimeInterval(-60),
                    windowEnd: now
                )
            }
        )
        addTeardownBlock { @MainActor in
            runtime.automaticSyncRuntime.stopAdmission()
            await runtime.automaticSyncRuntime.cancelAndWait()
            await runtime.viewModel.waitForBootstrapAndForegroundWork()
            fixture.removeOwnedStores()
        }
        await runtime.viewModel.bootstrap()
        await fixture.join(runtime)
        XCTAssertTrue(try fixture.outbox.pendingItems().isEmpty)
        quantityReads = 0

        let eligibleTypeCodes = ["heart_rate", "steps"]
        try fixture.background.markPendingObserverTypeCodes(eligibleTypeCodes)
        let pending = try fixture.pending()
        runtime.viewModel.directExecutionContext = { _, _ in .limited }
        let head = try fixture.enqueueWaitingSteps()
        _ = try await fixture.delivery().publishPendingFIFOHead()
        let headPayload = try Data(contentsOf: head.fileURL)
        try fixture.background.recordAttempt(AutomaticReadJob("heart_rate"),
            in: eligibleTypeCodes
        )
        XCTAssertEqual(
            fixture.background.automaticSyncTypeCodesInContinuationOrder(eligibleTypeCodes).first,
            "steps"
        )

        runtime.viewModel.requestBackgroundSyncEnabled(true)
        await runtime.viewModel.waitForAutomaticSyncPreferenceWorkForTesting()
        await fixture.join(runtime)

        XCTAssertTrue(runtime.viewModel.backgroundSyncEnabled)
        XCTAssertTrue(fixture.reads.isEmpty, "The retained FIFO must still defer Steps collection.")
        XCTAssertEqual(quantityReads, 1, "Deferring Steps must not abort the independent lane snapshot.")
        let after = try fixture.outbox.pendingItems()
        XCTAssertGreaterThan(after.count, 1)
        XCTAssertEqual(after.first?.id, head.id)
        XCTAssertEqual(try Data(contentsOf: head.fileURL), headPayload)
        XCTAssertEqual(try fixture.pending(), pending)
        #endif
    }

    func testAutomaticSyncOFFBlocksForegroundCatchUp() async throws {
        let (fixture, runtime) = try makeFixture(representation: .raw, enabled: false)
        fixture.offerData = true
        try fixture.background.markPendingObserverTypeCodes(["steps"])
        let pending = try fixture.pending()
        await runtime.bootstrap()
        await fixture.join(runtime)
        XCTAssertTrue(runtime.viewModel.canSendConnectionTest)
        XCTAssertFalse(runtime.viewModel.automaticSyncRuntimeIsReady)
        XCTAssertGreaterThanOrEqual(fixture.platformDrains, 2,
            "OFF bootstrap must complete both ordinary and exclusive-transfer drains.")

        runtime.runForegroundCatchUpIfNeeded()
        await fixture.join(runtime)

        XCTAssertTrue(fixture.reads.isEmpty)
        XCTAssertEqual(fixture.ownersStarted, 0)
        XCTAssertEqual(fixture.deliveryConstructions, 0)
        XCTAssertTrue(try fixture.outbox.pendingItems().isEmpty)
        XCTAssertEqual(try fixture.pending(), pending)
        try fixture.assertOldProgress()
    }

    func testForegroundEntryBeforeReadinessResumesAfterBootstrap() async throws {
        try await AppTestRow.run(MailboxLaunchFixture.Representation.allCases) { representation, row in
            let entered = expectation(description: "bootstrap cleanup suspended before foreground entry")
            let barrier = BlockingBootstrapCleanup(onStart: { entered.fulfill() }, onCancel: {})
            let (fixture, runtime) = try makeFixture(row: row, representation: representation, cleanup: barrier)
            fixture.offerData = true
            try fixture.admitObserver(runtime)
            let bootstrap = Task { @MainActor in await runtime.bootstrap() }
            row.onCleanup {
                barrier.release()
                await bootstrap.value
            }
            await fulfillment(of: [entered], timeout: 5)
            XCTAssertFalse(runtime.viewModel.automaticSyncRuntimeIsReady)

            runtime.runForegroundCatchUpIfNeeded()
            XCTAssertTrue(fixture.reads.isEmpty)
            XCTAssertEqual(fixture.ownersStarted, 0)
            barrier.release()
            await bootstrap.value
            await fixture.join(runtime)

            XCTAssertTrue(runtime.viewModel.automaticSyncRuntimeIsReady)
            XCTAssertEqual(fixture.ownersStarted, 1)
            XCTAssertEqual(fixture.ownersFinished, 1)
            try await fixture.assertCollectedAndAcknowledge()
        }
    }

    func testRepeatedForegroundEntryDuringReadHasOneCollectionOwner() async throws {
        try await AppTestRow.run(MailboxLaunchFixture.Representation.allCases) { representation, row in
            let (fixture, runtime) = try makeFixture(row: row, representation: representation)
            await runtime.bootstrap()
            await fixture.join(runtime)
            try await fixture.arm(runtime)
            let startedBefore = fixture.ownersStarted
            let finishedBefore = fixture.ownersFinished
            let (suspension, completion) = try await suspendForegroundRead(row, fixture, runtime)

            runtime.runForegroundCatchUpIfNeeded()
            runtime.runForegroundCatchUpIfNeeded()
            runtime.runForegroundCatchUpIfNeeded()
            XCTAssertEqual(fixture.ownersStarted - startedBefore, 1)
            XCTAssertEqual(fixture.ownersFinished, finishedBefore)
            XCTAssertEqual(suspension.enteredCount, 1)
            XCTAssertEqual(suspension.returnedCount, 0)
            XCTAssertTrue(try fixture.outbox.pendingItems().isEmpty)
            try fixture.assertOldProgress()
            suspension.release()
            await completion()
            await fixture.join(runtime)

            XCTAssertEqual(fixture.ownersStarted - startedBefore, 1)
            XCTAssertEqual(fixture.ownersFinished - finishedBefore, 1)
            XCTAssertEqual(suspension.returnedCount, 1)
            try await fixture.assertCollectedAndAcknowledge()
        }
    }

    func testDisablingAutomaticSyncDuringReadRejectsReleasedResult() async throws {
        try await AppTestRow.run(MailboxLaunchFixture.Representation.allCases) { representation, row in
            let (fixture, runtime) = try makeFixture(row: row, representation: representation)
            await runtime.bootstrap()
            await fixture.join(runtime)
            try await fixture.arm(runtime)
            let admitted = try fixture.pending()
            let (suspension, completion) = try await suspendForegroundRead(row, fixture, runtime)
            let deliveryCalls = fixture.deliveryConstructions

            runtime.viewModel.requestBackgroundSyncEnabled(false)
            XCTAssertFalse(runtime.viewModel.automaticSyncToggleIsOn)
            XCTAssertFalse(fixture.background.isEnabled)
            XCTAssertEqual(suspension.returnedCount, 0)
            suspension.release()
            await completion()
            await runtime.viewModel.waitForAutomaticSyncDisableCleanup()
            await fixture.join(runtime)

            XCTAssertEqual(suspension.returnedCount, 1)
            XCTAssertEqual(fixture.ownersStarted, fixture.ownersFinished)
            XCTAssertFalse(runtime.viewModel.automaticSyncRuntimeIsReady)
            XCTAssertEqual(fixture.deliveryConstructions, deliveryCalls)
            XCTAssertTrue(try fixture.outbox.pendingItems().isEmpty)
            XCTAssertEqual(try fixture.pending(), admitted)
            try fixture.assertOldProgress()
            XCTAssertFalse(runtime.viewModel.statusIsError)
        }
    }

    func testConnectionReplacementDuringReadRejectsOldBindingResult() async throws {
        try await AppTestRow.run(MailboxLaunchFixture.Representation.allCases) { representation, row in
            let (fixture, runtime) = try makeFixture(row: row, representation: representation)
            await runtime.bootstrap()
            await fixture.join(runtime)
            try await fixture.arm(runtime)
            let admitted = try fixture.pending()
            let oldGeneration = fixture.settings.receiverSettingsGenerationToken
            let (suspension, completion) = try await suspendForegroundRead(row, fixture, runtime)
            let deliveryCalls = fixture.deliveryConstructions

            let replacementBinding = try fixture.replaceMailboxConnectionWhileOutboxIsEmpty()
            XCTAssertNotEqual(fixture.settings.receiverSettingsGenerationToken, oldGeneration)
            XCTAssertNotEqual(replacementBinding, fixture.identity.opaqueBinding)
            XCTAssertEqual(fixture.settings.receiverBindingID, replacementBinding)
            XCTAssertEqual(suspension.returnedCount, 0)
            suspension.release()
            await completion()
            await fixture.join(runtime)

            XCTAssertEqual(suspension.returnedCount, 1)
            XCTAssertEqual(fixture.ownersStarted, fixture.ownersFinished)
            XCTAssertEqual(fixture.deliveryConstructions, deliveryCalls)
            XCTAssertTrue(try fixture.outbox.pendingItems().isEmpty)
            XCTAssertEqual(try fixture.pending(), admitted)
            try fixture.assertOldProgress()
            for kind in [StepCountSyncBatchFactory.anchoredCursorKind, DailyActivityAggregateSyncPolicy.cursorKind] {
                XCTAssertNil(try fixture.cursors.cursorValue(
                    receiverBindingID: replacementBinding,
                    sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey, cursorKind: kind
                ))
            }
            XCTAssertFalse(fixture.proofs.hasUploadedRecords(lane: .steps, receiverBindingID: replacementBinding))
        }
    }

    private func suspendForegroundRead(
        _ row: AppTestRow,
        _ fixture: MailboxLaunchFixture,
        _ runtime: HealthBridgeCompanionApplicationRuntime
    ) async throws -> (MailboxLaunchReadSuspension, @MainActor () async -> Void) {
        let entered = expectation(description: "selected synthetic reader suspended")
        let suspension = MailboxLaunchReadSuspension(onEntry: { entered.fulfill() })
        fixture.readSuspension = suspension
        runtime.runForegroundCatchUpIfNeeded()
        await fulfillment(of: [entered], timeout: 5)
        XCTAssertEqual(suspension.enteredCount, 1)
        XCTAssertEqual(suspension.returnedCount, 0)
        XCTAssertTrue(runtime.viewModel.automaticSyncOwnerIsActive)
        let completion = try XCTUnwrap(runtime.automaticSyncRuntime.foregroundCatchUpCompletion())
        row.onCleanup {
            suspension.release()
            await completion()
        }
        return (suspension, completion)
    }

    private func makeFixture(
        row: AppTestRow? = nil,
        representation: MailboxLaunchFixture.Representation,
        enabled: Bool = true,
        mailboxOnly: Bool = false,
        hasPriorRawAnchor: Bool = true,
        cleanup: BlockingBootstrapCleanup? = nil
    ) throws -> (MailboxLaunchFixture, HealthBridgeCompanionApplicationRuntime) {
        #if !HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        throw XCTSkip("Build the App host and test target with HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST.")
        #else
        let fixture = try MailboxLaunchFixture(
            representation: representation, enabled: enabled, mailboxOnly: mailboxOnly,
            hasPriorRawAnchor: hasPriorRawAnchor
        )
        let runtime = try fixture.makeRuntime(cleanup: cleanup)
        let finish: @MainActor @Sendable () async -> Void = {
            cleanup?.release()
            fixture.readSuspension?.release()
            await runtime.viewModel.waitForAutomaticSyncDisableCleanup()
            await fixture.join(runtime)
            runtime.automaticSyncRuntime.stopAdmission()
            await runtime.automaticSyncRuntime.cancelAndWait()
            await fixture.join(runtime)
            XCTAssertEqual(fixture.ownersStarted, fixture.ownersFinished)
            fixture.removeOwnedStores()
        }
        if let row { row.onCleanup(finish) } else { addTeardownBlock(finish) }
        return (fixture, runtime)
        #endif
    }
}

@MainActor
private final class MailboxLaunchFixture {
    enum Representation: CaseIterable { case raw, daily }
    private enum StepsReadFailure: Error { case raw, daily }

    let root: URL
    let suiteName = "MailboxForegroundLaunchCatchUpTests.\(UUID().uuidString)"
    let defaults: UserDefaults
    let settings: ReceiverSettingsStore
    let background: BackgroundSyncSettingsStore
    let proofs: CoreLaneUploadProofStore
    let cursors: FileSyncCursorStore
    let sleep: FileSleepSyncManifestStore
    let outbox: FileOutbox
    let diagnostics: AutomaticSyncDiagnosticStore
    let keychain = MemoryMailboxKeychain()
    let keyService = "synthetic.launch.\(UUID().uuidString)"
    let keys: MailboxKeyStore
    let identity: MailboxConnectionIdentityV1
    let ackContext: MailboxAckContext
    let locator: MailboxResolvedLocatorV1
    let receiverSigning = Curve25519.Signing.PrivateKey()
    let receiverAgreement = Curve25519.KeyAgreement.PrivateKey()
    let previousAnchor: String
    let nextAnchor: String
    let previousDailyCursor: String
    let initialCursorBytes: Data
    let session: URLSession
    let representation: Representation
    let hasPriorRawAnchor: Bool
    var offerData = false
    var deleteAddedStep = false
    var pageRawSteps = false
    var failRawStepsRead = false
    var failDailyStepsRead = false
    var followUpRawAnchor: String?
    var offeredDailyAggregates: [HealthKitDailyActivityAggregate] = []
    var readSuspension: MailboxLaunchReadSuspension?
    var reads: [String] = []
    var deliveryConstructions = 0
    var platformDrains = 0
    var refreshesConsumed = 0
    var ownersStarted = 0
    var ownersFinished = 0
    private var admittedGenerations: [String: Int] = [:]
    private var envelopeNumber: UInt8 = 0
    private var registeredQueries: [HKQuery] = []

    init(
        representation: Representation, enabled: Bool, mailboxOnly: Bool = false, unpaired: Bool = false,
        hasPriorRawAnchor: Bool = true
    ) throws {
        self.representation = representation
        self.hasPriorRawAnchor = hasPriorRawAnchor
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MailboxLaunchNoNetworkURLProtocol.self]
        session = URLSession(configuration: configuration)
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("MailboxForegroundLaunchCatchUpTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let connectionTokens = MemoryReceiverTokenStore()
        settings = ReceiverSettingsStore(
            userDefaults: defaults, tokenStore: connectionTokens,
            preCutoverBackupStore: MemoryReceiverTokenStore(), synchronize: { true }
        )
        background = BackgroundSyncSettingsStore(userDefaults: defaults)
        proofs = CoreLaneUploadProofStore(userDefaults: defaults)
        cursors = try FileSyncCursorStore(fileURL: root.appendingPathComponent("cursors.json"))
        sleep = try FileSleepSyncManifestStore(fileURL: root.appendingPathComponent("sleep.json"))
        outbox = try FileOutbox(directory: root.appendingPathComponent("outbox"))
        diagnostics = AutomaticSyncDiagnosticStore(fileURL: root.appendingPathComponent("diagnostics.json"))
        keys = MailboxKeyStore(service: keyService, keychain: keychain)
        let device = try keys.loadOrCreate()
        let receiverID = Data(repeating: 0x51, count: 16)
        let deviceID = Data(repeating: 0x52, count: 16)
        identity = MailboxConnectionIdentityV1(
            receiverID: receiverID.hexV1, deviceID: deviceID.hexV1,
            devicePrincipal: "synthetic-launch-device",
            deviceSigningKeyID: device.signingKeyID, deviceAgreementKeyID: device.agreementKeyID,
            receiverSigningKeyID: try DeliveryProtocolV1.keyID(
                algorithm: "ed25519", publicKey: receiverSigning.publicKey.rawRepresentation
            ),
            receiverAgreementKeyID: try DeliveryProtocolV1.keyID(
                algorithm: "x25519", publicKey: receiverAgreement.publicKey.rawRepresentation
            ),
            receiverSigningPublicKey: receiverSigning.publicKey.rawRepresentation.base64URLEncodedString(),
            receiverAgreementPublicKey: receiverAgreement.publicKey.rawRepresentation.base64URLEncodedString(),
            opaqueBinding: Data(repeating: 0x53, count: 32).base64URLEncodedString(),
            connectionGeneration: 1
        )
        if unpaired {
            // Fresh-pairing tests deliberately leave the real connection store empty.
        } else if mailboxOnly {
            // Seed the existing validated V2 representation of a committed
            // Mailbox connection. This tests cold restore, not enrollment.
            let record = ReceiverConnectionRecordV2(
                localScope: ReceiverLocalConnectionScopeV1(generation: 1, bindingID: identity.opaqueBinding),
                mailboxIdentity: .available(identity),
                activation: .paired(activeTransport: .mailbox),
                transportConfigurations: [
                    .mailbox(activation: .active, configuration: MailboxConnectionConfigurationV1()),
                ]
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try connectionTokens.saveToken(
                "health-bridge-connection-v2:" + encoder.encode(record).base64EncodedString()
            )
        } else {
            try settings.saveMailboxPairing(
                receiverURLString: "http://127.0.0.1:8765/v1/batches",
                bearerToken: "synthetic-unused-launch-credential",
                mailboxIdentity: identity, expectedGeneration: settings.receiverSettingsGenerationToken
            )
        }
        ackContext = MailboxAckContext(
            receiverID: receiverID, deviceID: deviceID, receiverBindingID: identity.opaqueBinding,
            connectionGeneration: 1, deviceAgreementPrivateKey: try keys.agreementPrivateKey(),
            deviceAgreementKeyID: device.agreementKeyID,
            receiverSigningPublicKey: receiverSigning.publicKey, receiverSigningKeyID: identity.receiverSigningKeyID,
            receiverAgreementPublicKey: receiverAgreement.publicKey, receiverAgreementKeyID: identity.receiverAgreementKeyID,
            deviceSigningPublicKey: try Curve25519.Signing.PublicKey(rawRepresentation: device.signingPublicKey),
            deviceSigningKeyID: device.signingKeyID
        )
        let provider = root.appendingPathComponent("provider")
        try FileManager.default.createDirectory(at: provider, withIntermediateDirectories: true)
        locator = try MailboxLocatorV1.resolveIsolated(
            providerRoot: provider, containerIdentifier: "synthetic.launch",
            receiverComponent: identity.receiverID, deviceComponent: identity.deviceID,
            localRecordURL: root.appendingPathComponent("local/locator.json")
        )
        previousAnchor = try HealthKitAnchorCursorCodec.encode(HKQueryAnchor(fromValue: 41))
        nextAnchor = try HealthKitAnchorCursorCodec.encode(HKQueryAnchor(fromValue: 42))
        previousDailyCursor = HealthBridgeUTCFormatter.string(from: Date().addingTimeInterval(-172_800))
        // This models an existing installation with previously acknowledged raw Steps.
        // New reads must not replace this cursor or retire pending work without an ACK.
        if hasPriorRawAnchor {
            try cursors.saveCursorValue(
                previousAnchor, receiverBindingID: identity.opaqueBinding,
                sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey,
                cursorKind: StepCountSyncBatchFactory.anchoredCursorKind
            )
            proofs.markUploadedRecords(lane: .steps, receiverBindingID: identity.opaqueBinding)
        }
        try cursors.saveCursorValue(
            previousDailyCursor, receiverBindingID: identity.opaqueBinding,
            sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey,
            cursorKind: DailyActivityAggregateSyncPolicy.cursorKind
        )
        initialCursorBytes = try Data(contentsOf: cursors.fileURL)
        try background.setEnabledDurably(enabled)
        CompanionHealthPermissionRequestStore(userDefaults: defaults).recordCompletedRequest(
            runtimeTypeCodes: HealthKitReadTypeCatalog.availableTypeCodes(
                forTypeCodes: HealthBridgeBackgroundSync.supportedUnifiedReadTypeCodes
            )
        )
    }

    func makeRuntime(
        cleanup: BlockingBootstrapCleanup?,
        nativeMailboxIO: NativeMailboxPairingIO? = nil,
        pairingStateStore: ReceiverPairingStateStore? = nil,
        firstReaderOverride: (@MainActor (String?, Date?, Date) async throws -> HealthKitAnchoredStepChanges)? = nil,
        deliveryOverride: (@MainActor () throws -> ProductionMailboxDelivery)? = nil,
        authorizationOverride: (@MainActor ([String]) async throws -> Void)? = nil,
        automaticSyncEligibleTypeCodesForTesting: [String] = ["steps"],
        readAnchoredWorkoutChanges: (@MainActor (
            String?, Date?, Date
        ) async throws -> HealthKitAnchoredWorkoutChanges)? = nil,
        readWorkoutHistory: (@MainActor (Date, Date) async throws -> [HealthKitWorkoutSummary])? = nil,
        readAnchoredQuantityChanges: (@MainActor (
            String, String?, Date?, Date
        ) async throws -> HealthKitAnchoredQuantityChanges)? = nil,
        readDailyActivityAggregatesOverride: (@MainActor (
            [String], Date, Date, Calendar
        ) async throws -> [HealthKitDailyActivityAggregate])? = nil
    ) throws -> HealthBridgeCompanionApplicationRuntime {
        let viewModel = HealthBridgeCompanionViewModel(
            receiverClient: ReceiverClient(session: session),
            settingsStore: settings,
            pairingStateStore: pairingStateStore ?? ReceiverPairingStateStore(
                pendingStore: MemoryReceiverTokenStore(), installationIDStore: MemoryReceiverTokenStore(),
                cancellationStore: MemoryReceiverTokenStore()
            ),
            backgroundSyncStore: background, automaticSyncDiagnosticStore: diagnostics,
            healthPermissionRequestStore: CompanionHealthPermissionRequestStore(userDefaults: defaults),
            healthHistoryDepthStore: HealthHistoryDepthSelectionStore(userDefaults: defaults),
            historicalBackfillStateStore: HealthHistoricalBackfillStateStore(userDefaults: defaults),
            quantityObservationStore: QuantityObservationStore(userDefaults: defaults),
            coreLaneUploadProofStore: proofs,
            acceptedTransferStore: makeResetTestTransferStore(root: root, defaults: defaults),
            outbox: outbox, outboxDirectoryURL: outbox.directoryURL,
            cursorStore: cursors, cursorStoreFileURL: cursors.fileURL,
            sleepManifestStore: sleep, sleepManifestFileURL: root.appendingPathComponent("sleep.json"),
            sleepResetEpochStore: SleepResetEpochStore(tokenStore: MemoryReceiverTokenStore(), epochFloorProvider: { 1 }),
            mailboxKeyStore: keys, nativeMailboxIO: nativeMailboxIO,
            readAnchoredStepChanges: firstReaderOverride ?? { [self] anchor, start, now in
                reads.append("raw")
                if hasPriorRawAnchor {
                    XCTAssertEqual(anchor, followUpRawAnchor == nil ? previousAnchor : nextAnchor)
                    XCTAssertNil(start)
                } else if reads == ["raw"] {
                    XCTAssertNil(anchor)
                    XCTAssertNotNil(start, "A cursorless automatic read must be bounded.")
                }
                if failRawStepsRead { throw StepsReadFailure.raw }
                let changes = rawChanges(
                    now: now, hasRecords: offerData && representation == .raw, resultAnchor: followUpRawAnchor
                )
                if representation == .raw, let readSuspension {
                    await readSuspension.wait()
                }
                return changes
            },
            readAnchoredWorkoutChanges: readAnchoredWorkoutChanges,
            readWorkoutHistory: readWorkoutHistory,
            automaticSyncEligibleTypeCodesForTesting: automaticSyncEligibleTypeCodesForTesting,
            readDailyActivityAggregates: readDailyActivityAggregatesOverride ?? { [self] types, start, end, calendar in
                reads.append("daily")
                XCTAssertEqual(types, ["steps"])
                if failDailyStepsRead { throw StepsReadFailure.daily }
                guard offerData else { return [] }
                let today = calendar.startOfDay(for: end)
                let yesterday = try XCTUnwrap(calendar.date(byAdding: .day, value: -1, to: today))
                XCTAssertLessThanOrEqual(start, yesterday)
                var aggregates: [HealthKitDailyActivityAggregate] = []
                var day = calendar.startOfDay(for: start)
                while day < today {
                    let nextDay = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: day))
                    aggregates.append(HealthKitDailyActivityAggregate(
                        typeCode: "steps", dayStart: day, dayEnd: nextDay, value: 123,
                        timeZoneIdentifier: calendar.timeZone.identifier
                    ))
                    day = nextDay
                }
                offeredDailyAggregates = aggregates
                if representation == .daily, let readSuspension {
                    await readSuspension.wait()
                }
                return aggregates
            },
            scheduleDirectBackgroundUploads: {
                XCTFail("Mailbox fixtures must not schedule direct uploads")
                return .init()
            },
            cancelInheritedLegacyUploads: {
                if let cleanup { return await cleanup.wait() }
                return BackgroundUploadCancellationResult(cancelledCount: 0, fullyFinalized: true)
            },
            platformBackgroundPayloadDrain: { [self] in platformDrains += 1; return true },
            productionMailboxDelivery: deliveryOverride ?? { [self] in try delivery() },
            readAnchoredQuantityChanges: readAnchoredQuantityChanges,
            requestProjectionReadAuthorization: authorizationOverride
        )
        let coordinator = HealthKitBackgroundDeliveryCoordinator(
            healthDataAvailable: { true },
            executeQuery: { [self] in registeredQueries.append($0) },
            stopQuery: { [self] query in registeredQueries.removeAll { $0 === query } },
            enableDelivery: { _, _ in },
            disableDelivery: { _ in }
        )
        let platform = AutomaticSyncRuntime.Platform(
            scheduleRefresh: { _ in }, cancelRefresh: {},
            consumeRefresh: { [self] in refreshesConsumed += 1 },
            setUploadAdmission: { _ in },
            beginBackgroundOwner: { [self] _ in
                ownersStarted += 1
                return { [self] in ownersFinished += 1 }
            },
            healthDataAvailable: { true }, backgroundDeliveryCoordinator: coordinator
        )
        return HealthBridgeCompanionApplicationRuntime(viewModel: viewModel, automaticSyncPlatform: platform)
    }

    func join(_ runtime: HealthBridgeCompanionApplicationRuntime) async {
        await runtime.automaticSyncRuntime.waitForForegroundCatchUp()
        await runtime.viewModel.waitForBootstrapAndForegroundWork()
        XCTAssertFalse(runtime.viewModel.automaticSyncOwnerIsActive)
    }

    func arm(_ runtime: HealthBridgeCompanionApplicationRuntime) async throws {
        XCTAssertTrue(runtime.viewModel.automaticSyncRuntimeIsReady)
        XCTAssertEqual(runtime.viewModel.automaticSyncSelectedEligibleTypeCodes(), ["steps"])
        if hasPriorRawAnchor {
            // Bootstrap sends an empty statistics observation even without readable values.
            // Establish an empty queue through its authenticated ACK, never by deleting it.
            let bootstrapItems = try outbox.pendingItems()
            XCTAssertEqual(bootstrapItems.count, 1)
            let bootstrapItem = try XCTUnwrap(bootstrapItems.first)
            let batch = try JSONDecoder().decode(HealthBridgeBatchV1.self, from: Data(contentsOf: bootstrapItem.fileURL))
            XCTAssertTrue(batch.samples.isEmpty)
            XCTAssertEqual(batch.sync.cursors.map(\.cursorKind), ["daily_projection_observation:steps"])
            XCTAssertEqual(bootstrapItem.deliveryState?.phase, .providerObserved)
            let pendingBeforeACK = try pending()
            let noACK = try await delivery().reconcilePendingFIFOHeadAcknowledgment(afterAcknowledgmentCheckpoint: nil)
            XCTAssertEqual(noACK.finalizedCount, 0)
            XCTAssertEqual(try outbox.pendingItems(), bootstrapItems)
            try await acknowledge(bootstrapItem)
            XCTAssertEqual(try pending(), pendingBeforeACK)
        } else {
            XCTAssertTrue(try outbox.pendingItems().isEmpty, "An empty first read does not warrant statistics.")
        }
        try assertOldProgress()
        XCTAssertTrue(try outbox.pendingItems().isEmpty)
        offerData = true
        reads.removeAll()
        try admitObserver(runtime)
        XCTAssertEqual(try pending().keys.sorted(), ["steps"])
        runtime.noteSceneLeftActive()
    }

    func admitObserver(_ runtime: HealthBridgeCompanionApplicationRuntime) throws {
        guard case .continueProcessing = runtime.viewModel.admitAutomaticSyncObserver(
            typeCode: "steps", diagnosticRunID: UUID()
        ) else {
            XCTFail("Existing durable observer admission must succeed")
            return
        }
        admittedGenerations = try pending()
    }

    func rawChanges(now: Date, hasRecords: Bool, resultAnchor: String? = nil) -> HealthKitAnchoredStepChanges {
        let start = now.addingTimeInterval(-120)
        let id = UUID()
        return HealthKitAnchoredStepChanges(
            stepSamples: hasRecords ? (0..<(pageRawSteps ? 500 : 1)).map { index in
                HealthKitStepSampleSummary(
                    uuid: index == 0 ? id : UUID(), start: start, end: start.addingTimeInterval(60), count: 17
                )
            } : [],
            deletedStepSamples: hasRecords && deleteAddedStep ? [.init(uuid: id, deletedAt: now)] : [],
            anchorCursorValue: hasRecords ? (resultAnchor ?? nextAnchor) : previousAnchor,
            windowStart: start, windowEnd: now
        )
    }

    func pending() throws -> [String: Int] { try background.loadPendingObserverTypeCodeGenerations() }

    func replaceMailboxConnectionWhileOutboxIsEmpty() throws -> String {
        XCTAssertTrue(try outbox.pendingItems().isEmpty)
        let replacement = MailboxConnectionIdentityV1(
            receiverID: identity.receiverID, deviceID: identity.deviceID,
            devicePrincipal: identity.devicePrincipal,
            deviceSigningKeyID: identity.deviceSigningKeyID,
            deviceAgreementKeyID: identity.deviceAgreementKeyID,
            receiverSigningKeyID: identity.receiverSigningKeyID,
            receiverAgreementKeyID: identity.receiverAgreementKeyID,
            receiverSigningPublicKey: identity.receiverSigningPublicKey,
            receiverAgreementPublicKey: identity.receiverAgreementPublicKey,
            opaqueBinding: Data(repeating: 0x54, count: 32).base64URLEncodedString(),
            connectionGeneration: identity.connectionGeneration + 1
        )
        try settings.beginTerminalCancellationIntent(expectedGeneration: settings.receiverSettingsGenerationToken)
        try settings.resolveTerminalCancellationForPrivateReset()
        XCTAssertTrue(try settings.receiverSettingsAreCleared())
        try settings.saveMailboxPairing(
            receiverURLString: "http://127.0.0.1:8765/v1/batches",
            bearerToken: "synthetic-unused-launch-credential",
            mailboxIdentity: replacement, expectedGeneration: settings.receiverSettingsGenerationToken
        )
        return replacement.opaqueBinding
    }

    func preACKCursorMap(_ entries: [String: String], allowRawProjectionTurn: Bool) -> [String: String] {
        guard allowRawProjectionTurn else { return entries }
        let source = HealthBridgeAppleHealthSource.phone.sourceKey
        let turnKey = "receiver_binding_v1#\(identity.opaqueBinding)#\(source)#mailbox_steps_projection_turn"
        return entries.filter { $0.key != turnKey }
    }

    func assertOldProgress(allowRawProjectionTurn: Bool = false) throws {
        let decoder = JSONDecoder()
        let initial = try decoder.decode([String: String].self, from: initialCursorBytes)
        let current = try decoder.decode([String: String].self, from: Data(contentsOf: cursors.fileURL))
        XCTAssertEqual(preACKCursorMap(current, allowRawProjectionTurn: allowRawProjectionTurn),
                       preACKCursorMap(initial, allowRawProjectionTurn: allowRawProjectionTurn))
        XCTAssertEqual(try cursors.cursorValue(
            receiverBindingID: identity.opaqueBinding, sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey,
            cursorKind: StepCountSyncBatchFactory.anchoredCursorKind
        ), hasPriorRawAnchor ? previousAnchor : nil)
        XCTAssertEqual(try cursors.cursorValue(
            receiverBindingID: identity.opaqueBinding, sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey,
            cursorKind: DailyActivityAggregateSyncPolicy.cursorKind
        ), previousDailyCursor)
        XCTAssertNil(try cursors.cursorValue(
            receiverBindingID: identity.opaqueBinding, sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey,
            cursorKind: GenericQuantitySyncBatchFactory.automaticAnchoredCursorKind(for: "steps")
        ))
        XCTAssertEqual(proofs.hasUploadedRecords(lane: .steps, receiverBindingID: identity.opaqueBinding), hasPriorRawAnchor)
        XCTAssertFalse(proofs.hasUploadedRecords(lane: .workouts, receiverBindingID: identity.opaqueBinding))
    }

    func enqueueWaitingSteps() throws -> FileOutboxItem {
        let now = Date()
        let payload = try JSONEncoder().encode(StepCountSyncBatchFactory.makeAnchoredStepBatch(
            changes: rawChanges(now: now, hasRecords: true), generatedAt: now
        ))
        return try XCTUnwrap(outbox.enqueueSequence(
            [payload], receiverIdentity: identity.opaqueBinding,
            cursorCheckpoint: FileOutboxCursorCheckpoint(
                receiverIdentity: identity.opaqueBinding, sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey,
                cursorKind: StepCountSyncBatchFactory.anchoredCursorKind, cursorValue: nextAnchor,
                coreLaneUploadProof: .steps
            )
        ).first)
    }

    func completedDailyTotal(for typeCode: String, end: Date, calendar: Calendar) throws -> [HealthKitDailyActivityAggregate] {
        let today = calendar.startOfDay(for: end)
        let yesterday = try XCTUnwrap(calendar.date(byAdding: .day, value: -1, to: today))
        return [HealthKitDailyActivityAggregate(
            typeCode: typeCode, dayStart: yesterday, dayEnd: today, value: 1,
            timeZoneIdentifier: calendar.timeZone.identifier
        )]
    }

    func enqueueWaitingQuantity(
        typeCode: String,
        cursorKind: String? = nil,
        pendingGenerationRetirements: [String: Int]
    ) throws -> FileOutboxItem {
        let now = Date()
        let batch = try XCTUnwrap(GenericQuantitySyncBatchFactory.makeQuantityBatch(
            samples: [HealthKitQuantitySampleSummary(
                uuid: try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000172")),
                typeCode: typeCode,
                start: now.addingTimeInterval(-120),
                end: now.addingTimeInterval(-60),
                value: 70
            )],
            selectedTypeCodes: [typeCode],
            windowStart: now.addingTimeInterval(-120),
            windowEnd: now,
            generatedAt: now
        ))
        let payload = try HealthBridgeBatchEncoder().encode(batch)
        return try XCTUnwrap(outbox.enqueueSequence(
            [payload],
            receiverIdentity: identity.opaqueBinding,
            cursorCheckpoint: FileOutboxCursorCheckpoint(
                receiverIdentity: identity.opaqueBinding,
                sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey,
                cursorKind: cursorKind
                    ?? GenericQuantitySyncBatchFactory.automaticAnchoredCursorKind(for: typeCode),
                cursorValue: nextAnchor
            ),
            pendingGenerationRetirements: pendingGenerationRetirements
        ).first)
    }

    func publishBacklog(count: Int) async throws -> [FileOutboxItem] {
        for index in 0..<count {
            _ = try enqueueWaitingQuantity(
                typeCode: "heart_rate", cursorKind: "synthetic-quantity-\(index)", pendingGenerationRetirements: [:]
            )
        }
        _ = try await delivery().deliverPending()
        let items = try outbox.pendingItems()
        XCTAssertEqual(items.count, count)
        XCTAssertTrue(items.allSatisfy { $0.deliveryState?.phase == .providerObserved })
        return items
    }

    func components() -> ProductionMailboxComponents {
        let locator = locator
        let lookup = FileOutboxMailboxAckLookup(outbox: outbox, deviceSigningPublicKey: ackContext.deviceSigningPublicKey)
        let transport = MailboxTransport(
            outbox: outbox,
            context: MailboxTransportContext(
                receiverID: ackContext.receiverID, deviceID: ackContext.deviceID,
                receiverBindingID: identity.opaqueBinding, connectionGeneration: 1,
                receiverAgreementPublicKey: receiverAgreement.publicKey, receiverAgreementKeyID: identity.receiverAgreementKeyID,
                deviceSigningPublicKey: ackContext.deviceSigningPublicKey, deviceSigningKeyID: identity.deviceSigningKeyID
            ),
            sealer: DeliveryProtocolMailboxEnvelopeSealer(keyStore: keys), locate: { locator },
            publisher: POSIXMailboxEnvelopePublisher(),
            envelopeID: { [self] in
                envelopeNumber += 1
                return Data(repeating: envelopeNumber, count: 16)
            },
            nowMilliseconds: { Int64(Date().timeIntervalSince1970 * 1_000) },
            isCancelled: { withUnsafeCurrentTask { $0?.isCancelled ?? false } },
            observe: { url, digest in
                SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined() == digest
            }
        )
        return ProductionMailboxComponents(
            identity: identity, deviceSigningPublicKey: ackContext.deviceSigningPublicKey,
            ackContext: ackContext, transport: transport, ackLookup: lookup,
            scanner: MailboxAckScanner(context: ackContext, lookup: lookup, locate: { locator }), locate: { locator }
        )
    }

    func delivery() throws -> ProductionMailboxDelivery {
        deliveryConstructions += 1
        let components = components()
        return ProductionMailboxDelivery(
            settingsStore: settings, outbox: outbox, cursorStore: cursors, proofStore: proofs,
            pendingGenerationStore: background, sleepStore: sleep, keyStore: keys,
            componentsFactory: { components }
        )
    }

    #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
    func nativeFlowComponents(peer: ExchangePeer) throws -> ProductionMailboxComponents {
        let record = try XCTUnwrap(settings.currentConnectionRecordV2())
        guard record.activation == .paired(activeTransport: .mailbox),
              case .available(let committedIdentity) = record.mailboxIdentity else {
            throw ExchangeFailure.invalidPeer
        }
        XCTAssertEqual(record.localScope.bindingID, committedIdentity.opaqueBinding)
        XCTAssertEqual(settings.receiverBindingID, committedIdentity.opaqueBinding)
        XCTAssertEqual(committedIdentity.opaqueBinding, peer.expectedBinding)
        let device = try keys.loadOrCreate()
        XCTAssertEqual(device.signingKeyID, committedIdentity.deviceSigningKeyID)
        XCTAssertEqual(device.agreementKeyID, committedIdentity.deviceAgreementKeyID)
        XCTAssertEqual(committedIdentity.receiverSigningPublicKey, ExchangePeer.b64(peer.signing.publicKey.rawRepresentation))
        XCTAssertEqual(committedIdentity.receiverAgreementPublicKey, ExchangePeer.b64(peer.agreement.publicKey.rawRepresentation))
        XCTAssertEqual(committedIdentity.receiverSigningKeyID, try DeliveryProtocolV1.keyID(
            algorithm: "ed25519", publicKey: peer.signing.publicKey.rawRepresentation))
        XCTAssertEqual(committedIdentity.receiverAgreementKeyID, try DeliveryProtocolV1.keyID(
            algorithm: "x25519", publicKey: peer.agreement.publicKey.rawRepresentation))
        let receiverID = try XCTUnwrap(Data(hexV1: committedIdentity.receiverID))
        let deviceID = try XCTUnwrap(Data(hexV1: committedIdentity.deviceID))
        let protocolGeneration = try XCTUnwrap(Int64(exactly: committedIdentity.connectionGeneration))
        let signing = try Curve25519.Signing.PublicKey(rawRepresentation: device.signingPublicKey)
        let context = MailboxAckContext(
            receiverID: receiverID, deviceID: deviceID,
            receiverBindingID: committedIdentity.opaqueBinding, connectionGeneration: protocolGeneration,
            deviceAgreementPrivateKey: try keys.agreementPrivateKey(), deviceAgreementKeyID: device.agreementKeyID,
            receiverSigningPublicKey: peer.signing.publicKey, receiverSigningKeyID: committedIdentity.receiverSigningKeyID,
            receiverAgreementPublicKey: peer.agreement.publicKey, receiverAgreementKeyID: committedIdentity.receiverAgreementKeyID,
            deviceSigningPublicKey: signing, deviceSigningKeyID: device.signingKeyID
        )
        let provider = root.appendingPathComponent("native-flow-local-provider")
        try FileManager.default.createDirectory(at: provider, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let isolated = try MailboxLocatorV1.resolveIsolated(
            providerRoot: provider, containerIdentifier: "synthetic.native.first.flow",
            receiverComponent: committedIdentity.receiverID, deviceComponent: committedIdentity.deviceID,
            localRecordURL: root.appendingPathComponent("native-flow-local/locator.json")
        )
        for lane in isolated.lanes.values {
            XCTAssertTrue(lane.standardizedFileURL.path.hasPrefix(root.standardizedFileURL.path + "/"))
        }
        let lookup = FileOutboxMailboxAckLookup(outbox: outbox, deviceSigningPublicKey: signing)
        let transport = MailboxTransport(
            outbox: outbox,
            context: MailboxTransportContext(
                receiverID: receiverID, deviceID: deviceID,
                receiverBindingID: committedIdentity.opaqueBinding, connectionGeneration: protocolGeneration,
                receiverAgreementPublicKey: peer.agreement.publicKey,
                receiverAgreementKeyID: committedIdentity.receiverAgreementKeyID,
                deviceSigningPublicKey: signing, deviceSigningKeyID: device.signingKeyID
            ),
            sealer: DeliveryProtocolMailboxEnvelopeSealer(keyStore: keys), locate: { isolated },
            publisher: POSIXMailboxEnvelopePublisher(),
            envelopeID: { [self] in
                envelopeNumber += 1
                return Data(repeating: envelopeNumber, count: 16)
            },
            nowMilliseconds: { Int64(Date().timeIntervalSince1970 * 1_000) },
            isCancelled: { withUnsafeCurrentTask { $0?.isCancelled ?? false } },
            observe: { url, digest in
                guard url.standardizedFileURL.path.hasPrefix(provider.standardizedFileURL.path + "/") else {
                    throw ExchangeFailure.invalidPeer
                }
                return ExchangePeer.hex(ExchangePeer.hash(try Data(contentsOf: url))) == digest
            }
        )
        return ProductionMailboxComponents(
            identity: committedIdentity, deviceSigningPublicKey: signing,
            ackContext: context, transport: transport, ackLookup: lookup,
            scanner: MailboxAckScanner(context: context, lookup: lookup, locate: { isolated }),
            locate: { isolated }
        )
    }

    func nativeFlowDelivery(peer: ExchangePeer) throws -> ProductionMailboxDelivery {
        deliveryConstructions += 1
        let components = try nativeFlowComponents(peer: peer)
        return ProductionMailboxDelivery(
            settingsStore: settings, outbox: outbox, cursorStore: cursors, proofStore: proofs,
            pendingGenerationStore: background, sleepStore: sleep, keyStore: keys,
            componentsFactory: { components }
        )
    }
    #endif

    func assertCollectedAndAcknowledge() async throws {
        XCTAssertEqual(reads, representation == .raw ? ["raw"] : ["raw", "daily"],
            "After natural foreground completion, the selected HealthKit input must have been read.")
        let items = try outbox.pendingItems()
        XCTAssertEqual(items.count, 1, "The new representation must be durably queued before ACK.")
        let item = try XCTUnwrap(items.first)
        let payload = try Data(contentsOf: item.fileURL)
        let batch = try JSONDecoder().decode(HealthBridgeBatchV1.self, from: payload)
        let expectedCount = representation == .raw ? 1 : offeredDailyAggregates.count
        XCTAssertGreaterThan(expectedCount, 0)
        XCTAssertEqual(batch.samples.map(\.typeCode), Array(repeating: "steps", count: expectedCount))
        XCTAssertEqual(batch.samples.map { $0.metadata["sample_kind"] },
            Array(repeating: representation == .raw ? "raw_quantity" : "daily_aggregate", count: expectedCount))
        XCTAssertEqual(batch.samples.map(\.value), Array(repeating: representation == .raw ? 17 : 123, count: expectedCount))
        let admitted = try pending()
        XCTAssertEqual(admitted, admittedGenerations)
        let generation = try XCTUnwrap(admitted["steps"])
        XCTAssertEqual(try outbox.hasPendingGenerationRetirement(typeCode: "steps", generation: generation), representation == .daily)
        try assertOldProgress(allowRawProjectionTurn: representation == .raw)
        XCTAssertEqual(item.deliveryState?.phase, .providerObserved)
        let summaryWithoutACK = try await delivery().reconcilePendingFIFOHeadAcknowledgment(afterAcknowledgmentCheckpoint: nil)
        XCTAssertEqual(summaryWithoutACK.finalizedCount, 0)
        XCTAssertEqual(try outbox.pendingItems().map(\.id), [item.id])
        XCTAssertEqual(try pending(), admitted)
        try assertOldProgress(allowRawProjectionTurn: representation == .raw)

        try await acknowledge(item)
        XCTAssertTrue(try outbox.pendingItems().isEmpty)
        XCTAssertEqual(try pending(), representation == .raw ? admitted : [:])
        XCTAssertEqual(try cursors.cursorValue(
            receiverBindingID: identity.opaqueBinding, sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey,
            cursorKind: StepCountSyncBatchFactory.anchoredCursorKind
        ), representation == .raw ? nextAnchor : previousAnchor)
        let dailyCursor = try cursors.cursorValue(
            receiverBindingID: identity.opaqueBinding, sourceKey: HealthBridgeAppleHealthSource.phone.sourceKey,
            cursorKind: DailyActivityAggregateSyncPolicy.cursorKind
        )
        if representation == .daily {
            let expected = try XCTUnwrap(batch.sync.cursors.first {
                $0.cursorKind == DailyActivityAggregateSyncPolicy.cursorKind
            })
            XCTAssertEqual(dailyCursor, expected.cursorValue)
            XCTAssertNotEqual(dailyCursor, previousDailyCursor)
        } else {
            XCTAssertEqual(dailyCursor, previousDailyCursor)
        }
    }

    func writeAck(_ item: FileOutboxItem) throws {
        let payload = try Data(contentsOf: item.fileURL)
        let envelopeID = try components().transport.finalizedEnvelopeID(itemID: item.id)
        let ack = try DeliveryProtocolV1.sealAck(
            DeliveryReceiptV1(
                result: .committed,
                payloadSHA256: SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined(),
                receiptID: 1, datasetGeneration: 1,
                committedAtMS: Int64(Date().timeIntervalSince1970 * 1_000), errorCode: nil
            ),
            context: DeliveryAckSealContext(
                envelopeID: envelopeID, receiverID: ackContext.receiverID, deviceID: ackContext.deviceID,
                connectionGeneration: 1, deviceAgreementPublicKey: ackContext.deviceAgreementPrivateKey.publicKey,
                receiverSigningPrivateKey: receiverSigning, receiverAgreementPrivateKey: receiverAgreement
            )
        )
        let name = try MailboxLayoutV1.finalFileName(identifier: envelopeID.hexV1, kind: .acknowledgment)
        let lane = try XCTUnwrap(locator.lanes[.acks])
        try ack.write(to: lane.appendingPathComponent(name), options: [.withoutOverwriting])
    }

    func acknowledge(_ item: FileOutboxItem) async throws {
        try writeAck(item)
        let summary = try await delivery().reconcilePendingFIFOHeadAcknowledgment(afterAcknowledgmentCheckpoint: nil)
        XCTAssertEqual(summary.finalizedCount, 1)
        XCTAssertEqual(summary.hydration.requestedDownloadCount, 0)
    }

    func removeOwnedStores() {
        XCTAssertTrue(registeredQueries.isEmpty)
        session.invalidateAndCancel()
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: root)
    }
}

@MainActor
private final class MailboxLaunchReadSuspension {
    private let onEntry: () -> Void
    private var continuations: [CheckedContinuation<Void, Never>] = []
    private var released = false
    private(set) var enteredCount = 0
    private(set) var returnedCount = 0

    init(onEntry: @escaping () -> Void) { self.onEntry = onEntry }

    func wait() async {
        enteredCount += 1
        if enteredCount == 1 { onEntry() }
        if !released {
            await withCheckedContinuation { continuations.append($0) }
        }
        returnedCount += 1
    }

    func release() {
        released = true
        let pending = continuations
        continuations.removeAll()
        pending.forEach { $0.resume() }
    }
}

private final class MailboxLaunchNoNetworkURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        XCTFail("Mailbox launch fixtures must not issue network requests")
        client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
    }
    override func stopLoading() {}
}

// Independent synthetic receiver: current Python wire, CryptoKit and HBJCS1 only.
// Deliberately does not use any future native request/completion codec.
private final class ExchangePeer {
    static let invitationID = "00112233445566778899aabbccddeeff"
    static let invitationBytes = Data((0..<16).map { UInt8($0 * 17) })
    static let domain = "health-bridge/mailbox-pairing/v1/"
    let signing: Curve25519.Signing.PrivateKey
    let agreement: Curve25519.KeyAgreement.PrivateKey
    var tamper: String?
    var receiptTamper: String?
    var expectedBinding = ""

    init(signingByte: UInt8 = 0x31) throws {
        signing = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(repeating: signingByte, count: 32))
        agreement = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Data(repeating: 0x32, count: 32))
    }

    func invitation() throws -> ReceiverPairingInvitation {
        let object: [String: Any] = [
            "schema_id": "health_bridge.receiver_pairing_invitation.v2", "schema_version": "2.0.0",
            "label": "synthetic-native-iphone", "expires_at": "2099-01-01T00:00:00Z",
            "invitation_secret": "hbi_synthetic_native_invitation", "transport": "mailbox",
            "mailbox_protocol_version": 1,
            "mailbox_bootstrap": ["version": 1, "invitation_id": Self.invitationID,
                "receiver_signing_public_key": Self.b64(signing.publicKey.rawRepresentation),
                "receiver_agreement_public_key": Self.b64(agreement.publicKey.rawRepresentation)],
        ]
        return try ReceiverPairingInvitation(jsonData: JSONSerialization.data(withJSONObject: object))
    }

    static func installationHash(_ value: String) -> Data {
        hash(Data("health-bridge-pairing:installation:\(value)".utf8))
    }
    static func hash(_ bytes: Data) -> Data { Data(SHA256.hash(data: bytes)) }
    static func hex(_ bytes: Data) -> String { bytes.map { String(format: "%02x", $0) }.joined() }
    static func b64(_ bytes: Data) -> String {
        bytes.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    static func decoded(_ text: String) throws -> Data {
        let padded = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            + String(repeating: "=", count: (4 - text.count % 4) % 4)
        let bytes = try XCTUnwrap(Data(base64Encoded: padded))
        XCTAssertEqual(b64(bytes), text)
        return bytes
    }
    static func text(_ object: [String: Any], _ field: String) throws -> String {
        try XCTUnwrap(object[field] as? String, field)
    }
    static func canonical(_ object: [String: Any]) throws -> Data {
        var fields: [String: HBJCS1Value] = [:]
        for (key, value) in object {
            if let string = value as? String { fields[key] = .string(string) }
            else if let number = value as? Int { fields[key] = .integer(Int64(number)) }
            else if value is NSNull { fields[key] = .null }
            else { throw ExchangeFailure.invalidPeer }
        }
        return try DeliveryProtocolV1.encodeMetadata(.object(fields))
    }
    static func object(_ bytes: Data) throws -> [String: Any] {
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        XCTAssertEqual(try canonical(object), bytes, "Wire must be canonical HBJCS1")
        return object
    }
    static func domainBytes(_ suffix: String) -> Data { Data((domain + suffix).utf8) }
    static func key(_ shared: SharedSecret, salt: Data, purpose: String) -> SymmetricKey {
        shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: salt,
            sharedInfo: domainBytes(purpose), outputByteCount: 32)
    }
    static func keyID(_ algorithm: String, _ bytes: Data) -> String {
        hex(Data(hash(Data((algorithm + "\0").utf8) + bytes).prefix(16)))
    }
    static func write(_ bytes: Data, to url: URL) throws {
        try bytes.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    func completion(request bytes: Data, pending: ReceiverPendingPairing) throws -> Data {
        XCTAssertLessThanOrEqual(bytes.count, 65_536)
        var envelope = try Self.object(bytes)
        guard Set(envelope.keys) == Set([
            "v", "kind", "invitation_id", "sender_signing_public_key",
            "ephemeral_public_key", "nonce", "ciphertext", "signature",
        ]) else { throw ExchangeFailure.invalidPeer }
        XCTAssertEqual(envelope["v"] as? Int, 1)
        XCTAssertEqual(try Self.text(envelope, "kind"), "request")
        XCTAssertEqual(try Self.text(envelope, "invitation_id"), Self.invitationID)
        let deviceSigning = try Self.decoded(Self.text(envelope, "sender_signing_public_key"))
        let signature = try Self.decoded(Self.text(envelope, "signature"))
        envelope.removeValue(forKey: "signature")
        let signingKey = try Curve25519.Signing.PublicKey(rawRepresentation: deviceSigning)
        guard try signingKey.isValidSignature(signature,
            for: Self.domainBytes("request/signature\0") + Self.canonical(envelope)) else {
            throw ExchangeFailure.invalidPeer
        }
        let ciphertext = try Self.decoded(Self.text(envelope, "ciphertext"))
        envelope.removeValue(forKey: "ciphertext")
        let ephemeral = try Curve25519.KeyAgreement.PublicKey(
            rawRepresentation: Self.decoded(Self.text(envelope, "ephemeral_public_key")))
        let requestShared = try agreement.sharedSecretFromKeyAgreement(with: ephemeral)
        let nonce = try AES.GCM.Nonce(data: Self.decoded(Self.text(envelope, "nonce")))
        let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext.dropLast(16), tag: ciphertext.suffix(16))
        let plaintext = try AES.GCM.open(box,
            using: Self.key(requestShared, salt: Self.invitationBytes, purpose: "request/key"),
            authenticating: Self.domainBytes("request/aad\0") + Self.canonical(envelope))
        let request = try Self.object(plaintext)
        guard Set(request.keys) == Set([
            "invitation_secret", "installation_id", "device_credential", "platform",
            "device_signing_public_key", "device_agreement_public_key",
        ]) else { throw ExchangeFailure.invalidPeer }
        XCTAssertEqual(try Self.text(request, "invitation_secret"), "hbi_synthetic_native_invitation")
        XCTAssertEqual(try Self.text(request, "installation_id"), pending.installationID)
        XCTAssertEqual(try Self.text(request, "device_credential"), pending.deviceCredential)
        XCTAssertEqual(try Self.text(request, "platform"), "ios")
        XCTAssertEqual(try Self.decoded(Self.text(request, "device_signing_public_key")), deviceSigning)
        let deviceAgreement = try Self.decoded(Self.text(request, "device_agreement_public_key"))
        let receiverSigning = signing.publicKey.rawRepresentation
        let receiverAgreement = agreement.publicKey.rawRepresentation
        let receiverID = Data(Self.hash(Data("health-bridge/mailbox/v1/receiver-id\0".utf8) + receiverSigning).prefix(16))
        let deviceID = Data(Self.hash(Data("health-bridge/mailbox/v1/device-id\0".utf8)
            + Self.installationHash(pending.installationID)).prefix(16))
        expectedBinding = Self.b64(Self.hash(Data("health-bridge/mailbox/v1/connection-binding\0".utf8)
            + receiverID + deviceID + deviceSigning + deviceAgreement + receiverSigning + receiverAgreement))
        var payload: [String: Any] = [
            "schema_id": "health_bridge.receiver_pairing_completion.v1", "schema_version": "1.0.0",
            "label": "synthetic-native-iphone", "receiver_url": NSNull(), "mailbox_protocol_version": 1,
            "mailbox_receiver_id": Self.hex(receiverID), "mailbox_device_id": Self.hex(deviceID),
            "mailbox_receiver_binding_id": expectedBinding, "mailbox_connection_generation": 1,
            "mailbox_receiver_signing_public_key": Self.b64(receiverSigning),
            "mailbox_receiver_agreement_public_key": Self.b64(receiverAgreement),
            "mailbox_receiver_signing_key_id": Self.keyID("ed25519", receiverSigning),
            "mailbox_receiver_agreement_key_id": Self.keyID("x25519", receiverAgreement),
        ]
        if tamper == "installation" { payload["mailbox_device_id"] = String(repeating: "9", count: 32) }
        if tamper == "binding" { payload["mailbox_receiver_binding_id"] = Self.b64(Data(repeating: 0x99, count: 32)) }
        let digest = Self.hash(bytes)
        let salt = Self.invitationBytes + digest
        let shared = try agreement.sharedSecretFromKeyAgreement(
            with: Curve25519.KeyAgreement.PublicKey(rawRepresentation: deviceAgreement))
        let nonceKey = Self.key(shared, salt: salt, purpose: "completion/nonce")
        let responseNonce = nonceKey.withUnsafeBytes { Data($0.prefix(12)) }
        let signer = tamper == "receiverTrust"
            ? try Curve25519.Signing.PrivateKey(rawRepresentation: Data(repeating: 0x45, count: 32)) : signing
        var response: [String: Any] = ["v": 1, "kind": "completion",
            "invitation_id": tamper == "invitation" ? String(repeating: "9", count: 32) : Self.invitationID,
            "sender_signing_public_key": Self.b64(signer.publicKey.rawRepresentation),
            "request_sha256": tamper == "requestDigest" ? String(repeating: "9", count: 64) : Self.hex(digest),
            "nonce": Self.b64(responseNonce)]
        let sealed = try AES.GCM.seal(Self.canonical(payload),
            using: Self.key(shared, salt: salt, purpose: "completion/key"), nonce: AES.GCM.Nonce(data: responseNonce),
            authenticating: Self.domainBytes("completion/aad\0") + Self.canonical(response))
        response["ciphertext"] = Self.b64(sealed.ciphertext + sealed.tag)
        response["signature"] = try Self.b64(signer.signature(for:
            Self.domainBytes("completion/signature\0") + Self.canonical(response)))
        return try Self.canonical(response)
    }

    func cancelled(cancel: Data, request: Data) throws -> Data {
        var intent = try Self.object(cancel)
        guard Set(intent.keys) == Set([
            "v", "kind", "invitation_id", "request_sha256", "sender_signing_public_key", "signature",
        ]) else { throw ExchangeFailure.invalidPeer }
        let original = try Self.object(request)
        XCTAssertEqual(intent["v"] as? Int, 1)
        XCTAssertEqual(try Self.text(intent, "kind"), "cancel")
        XCTAssertEqual(try Self.text(intent, "invitation_id"), Self.invitationID)
        XCTAssertEqual(try Self.text(intent, "request_sha256"), Self.hex(Self.hash(request)))
        XCTAssertEqual(try Self.text(intent, "sender_signing_public_key"), try Self.text(original, "sender_signing_public_key"))
        let signature = try Self.decoded(Self.text(intent, "signature"))
        intent.removeValue(forKey: "signature")
        let device = try Curve25519.Signing.PublicKey(rawRepresentation:
            Self.decoded(Self.text(original, "sender_signing_public_key")))
        guard try device.isValidSignature(signature,
            for: Self.domainBytes("cancel/signature\0") + Self.canonical(intent)) else {
            throw ExchangeFailure.invalidPeer
        }
        var receipt: [String: Any] = ["v": 1, "kind": "cancelled", "invitation_id": Self.invitationID,
            "request_sha256": Self.hex(Self.hash(request)), "sender_signing_public_key": Self.b64(signing.publicKey.rawRepresentation)]
        if receiptTamper == "requestDigest" { receipt["request_sha256"] = String(repeating: "9", count: 64) }
        receipt["signature"] = try Self.b64(signing.signature(for:
            Self.domainBytes("cancelled/signature\0") + Self.canonical(receipt)))
        if receiptTamper == "signature" { receipt["signature"] = Self.b64(Data(repeating: 0, count: 64)) }
        return try Self.canonical(receipt)
    }
}
