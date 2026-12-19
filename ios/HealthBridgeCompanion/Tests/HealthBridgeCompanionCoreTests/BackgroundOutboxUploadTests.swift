import Foundation
import XCTest
@testable import HealthBridgeCompanionCore

final class BackgroundOutboxUploadTests: XCTestCase {
    func testJournaledReceiptRequiresTheSameOwnerEndpointAndCredential() throws {
        let url = "https://receiver.example.test/mount/v1/batches"
        let token = "synthetic-credential"
        let owner = DirectUploadCompletionDescriptor(itemID: "file-1", receiverGeneration: "g1", receiverBindingID: "binding")
        let description = try BackgroundOutboxTaskDescriptor.taskDescription(
            forItemID: owner.itemID, receiverGeneration: owner.receiverGeneration, receiverBindingID: owner.receiverBindingID
        )
        let completion = try BatchResponseFixture.completion(bearerToken: token, taskDescription: description)
        let data = try JSONEncoder().encode(completion)
        XCTAssertNil(data.range(of: Data(token.utf8)))
        XCTAssertNil(data.range(of: Data("receiver.example.test".utf8)))
        let reopened = try JSONDecoder().decode(BackgroundUploadTaskCompletion.self, from: data)
        func scope(_ endpoint: String, _ credential: String) -> ReceiverSettingsStore.DirectUploadSnapshot {
            .init(binding: "binding", generation: "g1", direct: .init(receiverURLString: endpoint, bearerToken: credential))
        }
        XCTAssertTrue(reopened.matches(owner, authority: scope(url, token)))
        XCTAssertFalse(reopened.matches(owner, authority: scope(url, "other")))
        XCTAssertFalse(reopened.matches(owner, authority: scope("https://receiver.example.test/v1/batches", token)))
        XCTAssertFalse(reopened.matches(.init(itemID: "file-2", receiverGeneration: "g1", receiverBindingID: "binding"),
                                        authority: scope(url, token)))
        let legacy = try BatchResponseFixture.completion()
        XCTAssertFalse(legacy.matches(owner, authority: scope(url, token)))
    }

    func testReceiverUploadRequestFactoryBuildsTokenBackedJSONPostWithoutBody() throws {
        let url = try XCTUnwrap(URL(string: "https://receiver.example.test/v1/batches"))

        let request = try ReceiverUploadRequestFactory.makeJSONPostRequest(
            url: url,
            bearerToken: "  token-value  "
        )

        XCTAssertEqual(request.url, url)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer token-value")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertNil(request.httpBody)
    }

    func testOnlyReceiverBatchPathsMaySend() throws {
        for path in ["/health", "/v1/batches/health", "/v1/batches//", "/v1/batches%2F", "/v1/batches?other"] {
            let url = try XCTUnwrap(URL(string: "https://example.test" + path))
            XCTAssertThrowsError(try ReceiverUploadRequestFactory.makeJSONPostRequest(url: url, bearerToken: "synthetic"))
        }
    }

    func testReceiverUploadRequestFactoryRejectsEmptyBearerToken() throws {
        let url = try XCTUnwrap(URL(string: "https://receiver.example.test/v1/batches"))

        XCTAssertThrowsError(
            try ReceiverUploadRequestFactory.makeJSONPostRequest(url: url, bearerToken: " \n ")
        ) { error in
            XCTAssertEqual(error as? ReceiverUploadRequestFactoryError, .emptyBearerToken)
        }
    }

    func testBackgroundOutboxTaskDescriptorRoundTripsSafeItemIDGenerationAndBindingWithoutSecrets() throws {
        let itemID = "00000000000000000001-aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
        let receiverGeneration = "g123"
        let receiverBindingID = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"

        let description = try BackgroundOutboxTaskDescriptor.taskDescription(
            forItemID: itemID,
            receiverGeneration: receiverGeneration,
            receiverBindingID: receiverBindingID
        )

        XCTAssertEqual(BackgroundOutboxTaskDescriptor.itemID(fromTaskDescription: description), itemID)
        XCTAssertEqual(
            BackgroundOutboxTaskDescriptor.receiverGeneration(fromTaskDescription: description),
            receiverGeneration
        )
        XCTAssertEqual(
            BackgroundOutboxTaskDescriptor.receiverBindingID(fromTaskDescription: description),
            receiverBindingID
        )
        XCTAssertFalse(description.contains("Bearer"))
        XCTAssertFalse(description.contains("https://"))
        XCTAssertFalse(description.contains("/"))
    }

    func testBackgroundOutboxTaskDescriptorRejectsUnsafeItemIDsAndGenerations() {
        for unsafeID in ["", "../payload", "payload:token", "payload token", "payload/token", "payload\\token"] {
            XCTAssertThrowsError(
                try BackgroundOutboxTaskDescriptor.taskDescription(
                    forItemID: unsafeID,
                    receiverGeneration: "g1",
                    receiverBindingID: "binding-a"
                )
            )
        }
        for unsafeGeneration in ["", "g/1", "g:1", "g 1", "g.1"] {
            XCTAssertThrowsError(
                try BackgroundOutboxTaskDescriptor.taskDescription(
                    forItemID: "00000000000000000001-aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee",
                    receiverGeneration: unsafeGeneration,
                    receiverBindingID: "binding-a"
                )
            )
        }
        for unsafeBindingID in ["", "binding/a", "binding:a", "binding a", "binding.a"] {
            XCTAssertThrowsError(
                try BackgroundOutboxTaskDescriptor.taskDescription(
                    forItemID: "00000000000000000001-aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee",
                    receiverGeneration: "g1",
                    receiverBindingID: unsafeBindingID
                )
            )
        }
    }

    func testPlannerSchedulesOnlyOldestPendingItemToPreserveCursorOrder() throws {
        let directory = try temporaryDirectory()
        let outbox = try FileOutbox(directory: directory)
        let first = try outbox.enqueueForTesting(Data("one".utf8))
        _ = try outbox.enqueueForTesting(Data("two".utf8))
        _ = try outbox.enqueueForTesting(Data("three".utf8))
        let pending = try outbox.pendingItems()
        let receiverURL = try XCTUnwrap(URL(string: "https://receiver.example.test/v1/batches"))

        let plans = try BackgroundOutboxUploadPlanner.plan(
            pendingItems: pending,
            receiverURL: receiverURL,
            bearerToken: "token",
            receiverGeneration: "g1",
            receiverBindingID: "binding-a",
            alreadyScheduledItemIDs: []
        )

        XCTAssertEqual(plans.count, 1)
        XCTAssertEqual(plans[0].itemID, first.id)
        XCTAssertEqual(plans[0].receiverGeneration, "g1")
        XCTAssertEqual(plans[0].receiverBindingID, "binding-a")
        XCTAssertEqual(plans[0].fileURL.lastPathComponent, first.fileURL.lastPathComponent)
        XCTAssertEqual(plans[0].request.httpMethod, "POST")
        XCTAssertEqual(
            BackgroundOutboxTaskDescriptor.itemID(fromTaskDescription: plans[0].taskDescription),
            first.id
        )
        XCTAssertEqual(
            BackgroundOutboxTaskDescriptor.receiverBindingID(
                fromTaskDescription: plans[0].taskDescription
            ),
            "binding-a"
        )
    }

    func testPlannerDoesNotScheduleMoreWhenAnyBackgroundOutboxTaskIsAlreadyScheduled() throws {
        let directory = try temporaryDirectory()
        let outbox = try FileOutbox(directory: directory)
        let first = try outbox.enqueueForTesting(Data("one".utf8))
        _ = try outbox.enqueueForTesting(Data("two".utf8))
        let pending = try outbox.pendingItems()
        let receiverURL = try XCTUnwrap(URL(string: "https://receiver.example.test/v1/batches"))

        let plans = try BackgroundOutboxUploadPlanner.plan(
            pendingItems: pending,
            receiverURL: receiverURL,
            bearerToken: "token",
            receiverGeneration: "g1",
            receiverBindingID: "binding-a",
            alreadyScheduledItemIDs: [first.id]
        )

        XCTAssertTrue(plans.isEmpty)
        let transport = DirectHTTPTransport(
            receiverURL: receiverURL, bearerToken: "token", receiverGeneration: "g1",
            receiverBindingID: "binding-a", alreadyScheduledItemIDs: [first.id]
        ) { _ in XCTFail("Unproven input must not overtake the live head") }
        XCTAssertEqual(try transport.deliver(DeliveryTransportInput(item: XCTUnwrap(pending.last))), .collected)
        var leased: [String] = []
        let unowned = DirectHTTPTransport(
            receiverURL: receiverURL, bearerToken: "token", receiverGeneration: "g1",
            receiverBindingID: "binding-a", alreadyScheduledItemIDs: []
        ) { leased.append($0.itemID) }
        XCTAssertEqual(try unowned.deliver(DeliveryTransportInput(item: first)), .published)
        XCTAssertEqual(try unowned.deliver(DeliveryTransportInput(item: XCTUnwrap(pending.last))), .collected)
        XCTAssertEqual(leased, [first.id])
    }

    func testPublicationKeepsResumedOwnersAcrossIndependentFailure() throws {
        let outbox = try FileOutbox(directory: temporaryDirectory())
        let items = try ["a", "b", "c"].map { try outbox.enqueueForTesting(Data($0.utf8)) }
        var resumed = Set<String>()
        let transport = DirectHTTPTransport(
            receiverURL: try XCTUnwrap(URL(string: "https://receiver.example.test/v1/batches")),
            bearerToken: "synthetic", receiverGeneration: "g1", receiverBindingID: "binding-a",
            alreadyScheduledItemIDs: []
        ) { plan in
            if plan.itemID == items[1].id { throw CocoaError(.fileWriteUnknown) }
            XCTAssertTrue(resumed.insert(plan.itemID).inserted)
        }
        let result = try transport.publish(items)
        XCTAssertEqual(result.resumed, resumed)
        XCTAssertEqual(Array(result.failures.keys), [items[1].id])
        XCTAssertEqual(resumed, [items[0].id, items[2].id])
        XCTAssertEqual(try outbox.pendingItems(), items)
    }

    func testPlannerRejectsEmptyTokenBeforeScheduling() throws {
        let receiverURL = try XCTUnwrap(URL(string: "https://receiver.example.test/v1/batches"))

        XCTAssertThrowsError(
            try BackgroundOutboxUploadPlanner.plan(
                pendingItems: [],
                receiverURL: receiverURL,
                bearerToken: "",
                receiverGeneration: "g1",
                receiverBindingID: "binding-a",
                alreadyScheduledItemIDs: [],
                maxTaskCount: 10
            )
        ) { error in
            XCTAssertEqual(error as? ReceiverUploadRequestFactoryError, .emptyBearerToken)
        }
    }

    func testOnlyDirectReceiptsSurviveReplayAndRetire() throws {
        let descriptor = DirectUploadCompletionDescriptor(
            itemID: "file", receiverGeneration: "g1", receiverBindingID: "binding-a"
        )
        let legacy = try JSONDecoder().decode(
            BackgroundUploadTaskCompletion.self,
            from: Data(#"{"statusCode":202,"hadTransportError":false}"#.utf8)
        )
        let health = try XCTUnwrap(URL(string: "https://receiver.example.test/mount/health"))
        let zeroReceipt = Data(String(decoding: BatchResponseFixture.receipt, as: UTF8.self)
            .replacingOccurrences(of: ":1", with: ":0").utf8)
        let batch = ConnectionTestBatchFactory.make()
        let impossible = HealthBridgeBatchV1(
            generatedAt: batch.generatedAt, exportWindow: batch.exportWindow,
            sources: [], healthTypes: [], samples: [], workouts: [], sleepSessions: [], deletedRecords: [],
            sync: HealthBridgeSyncContext(syncWindow: batch.sync.syncWindow, cursors: [])
        )
        let cases = try [
            legacy, BatchResponseFixture.completion(originalURL: health),
            BatchResponseFixture.completion(body: zeroReceipt, posted: HealthBridgeBatchEncoder().encode(impossible)),
            BatchResponseFixture.completion(body: BatchResponseFixture.receipt,
                                            posted: HealthBridgeBatchEncoder().encode(ConnectionTestBatchFactory.make())),
            BatchResponseFixture.completion(body: BatchResponseFixture.receipt.dropLast() + Data(",}".utf8)),
            BatchResponseFixture.completion(body: BatchResponseFixture.receipt.dropLast() + Data(#","source":"receiver"}"#.utf8)),
            BatchResponseFixture.completion(status: 200, body: BatchResponseFixture.portal, contentType: "text/html"),
            BatchResponseFixture.completion(status: 204), BatchResponseFixture.completion(status: 199),
            BatchResponseFixture.completion(status: 300), BatchResponseFixture.completion(finalURL: health),
            BatchResponseFixture.completion(redirectCount: 2), BatchResponseFixture.completion(redirectCount: nil),
            BatchResponseFixture.completion(contentType: "text/html"), BatchResponseFixture.completion(body: Data()),
            BatchResponseFixture.completion(body: Data(#"{"status":"accepted"}"#.utf8)),
            BatchResponseFixture.completion(body: BatchResponseFixture.receipt + Data(repeating: 32, count: 65_536)),
            BatchResponseFixture.completion(error: URLError(.timedOut)),
            BackgroundUploadTaskCompletion(originalRequest: nil, currentRequest: nil, redirectCount: nil,
                                           response: nil, responseBody: nil, expectation: nil, error: nil)
        ]
        for completion in cases {
            let journal = try JSONEncoder().encode(completion)
            XCTAssertFalse(String(decoding: journal, as: UTF8.self).contains("synthetic-private-portal"))
            XCTAssertFalse(String(decoding: journal, as: UTF8.self).contains(BatchResponseFixture.portal.base64EncodedString()))
            let replay = try JSONDecoder().decode(BackgroundUploadTaskCompletion.self, from: journal)
            XCTAssertFalse(replay.isAcceptedResponse)
            XCTAssertEqual(DirectUploadFinalizer.finish(
                descriptor: descriptor, completion: replay,
                currentReceiverGeneration: "g1", currentReceiverBindingID: "binding-a",
                recoverSleepBaseline: { _, _ in XCTFail("Unexpected recovery") },
                retire: { _, _ in XCTFail("Unverified receipt retired an item") }
            ), .retained)
        }
    }

    func testCompletionPolicyRequiresReceiptAndCurrentReceiverGeneration() throws {
        let completion = try BatchResponseFixture.completion()
        XCTAssertTrue(
            BackgroundOutboxUploadCompletionPolicy.shouldMarkUploaded(
                completion: completion,
                taskReceiverGeneration: "g1",
                currentReceiverGeneration: "g1",
                taskReceiverBindingID: "binding-a",
                currentReceiverBindingID: "binding-a"
            )
        )
        XCTAssertFalse(
            BackgroundOutboxUploadCompletionPolicy.shouldMarkUploaded(
                completion: completion,
                taskReceiverGeneration: "g1",
                currentReceiverGeneration: "g2",
                taskReceiverBindingID: "binding-a",
                currentReceiverBindingID: "binding-a"
            )
        )
        XCTAssertFalse(
            BackgroundOutboxUploadCompletionPolicy.shouldMarkUploaded(
                completion: completion,
                taskReceiverGeneration: "g1",
                currentReceiverGeneration: "g1",
                taskReceiverBindingID: "binding-a",
                currentReceiverBindingID: "binding-b"
            )
        )
    }

    func testCompletionPolicyParsesOnlyTypedSleepEpochConflictBodies() throws {
        let body = Data(#"{"error":"sleep_baseline_reset_epoch_conflict","minimum_reset_epoch":200}"#.utf8)
        let health = try XCTUnwrap(URL(string: "https://receiver.example.test/health"))
        XCTAssertEqual(try BatchResponseFixture.conflict(200).sleepMinimumResetEpoch, 200)
        let invalid = try [
            JSONDecoder().decode(BackgroundUploadTaskCompletion.self, from: Data(
                #"{"statusCode":409,"hadTransportError":false,"verifiedSleepFloor":200}"#.utf8
            )),
            BatchResponseFixture.completion(status: 500, body: body),
            BatchResponseFixture.completion(status: 409, body: body, contentType: "text/html"),
            BatchResponseFixture.completion(status: 409, body: body, originalURL: health),
            BatchResponseFixture.completion(status: 409, body: body, finalURL: health),
            BatchResponseFixture.completion(status: 409, body: body, redirectCount: 1),
            BatchResponseFixture.completion(status: 409, body: body + Data(repeating: 32, count: 65_536)),
            BatchResponseFixture.completion(status: 409, body: body.dropLast() + Data(",}".utf8)),
            BatchResponseFixture.completion(status: 409, body: body.dropLast() + Data(#","minimum_reset_epoch":7}"#.utf8)),
            BatchResponseFixture.completion(status: 409, body: Data(#"{"error":"other","minimum_reset_epoch":200}"#.utf8)),
            JSONDecoder().decode(BackgroundUploadTaskCompletion.self, from: Data(
                #"{"statusCode":409,"hadTransportError":false,"sleepMinimumResetEpoch":200}"#.utf8
            ))
        ]
        for completion in invalid {
            XCTAssertNil(completion.sleepMinimumResetEpoch)
            XCTAssertFalse(completion.isAcceptedResponse)
        }
    }

    func testBackgroundEventCompletionWaitsForUploadFinalization() throws {
        let coordinator = BackgroundEventFinalizationCoordinator<Int>()
        var completionCount = 0

        XCTAssertNil(coordinator.setCompletionHandler { completionCount += 1 })
        coordinator.begin(41)
        XCTAssertEqual(coordinator.pendingIDsSnapshot(), Set([41]))
        XCTAssertNil(coordinator.markEventsFinished())
        XCTAssertEqual(completionCount, 0)

        // A callback received after iOS closed this delivery cycle belongs
        // to a later cycle, even if reconciliation of 41 is still suspended.
        coordinator.begin(42)
        let completion = try XCTUnwrap(coordinator.complete(41))
        completion()

        XCTAssertEqual(completionCount, 1)
        XCTAssertEqual(coordinator.pendingIDsSnapshot(), [42])
        XCTAssertNil(coordinator.complete(42))
        XCTAssertNil(coordinator.complete(41))
    }

    func testBackgroundEventCompletionDoesNotCarryAcrossUIKitWakeCycles() throws {
        let coordinator = BackgroundEventFinalizationCoordinator<Int>()
        var completionCount = 0

        XCTAssertNil(coordinator.markEventsFinished())
        XCTAssertNil(coordinator.setCompletionHandler { completionCount += 1 })
        XCTAssertEqual(completionCount, 0)

        let completion = try XCTUnwrap(coordinator.markEventsFinished())
        completion()

        XCTAssertEqual(completionCount, 1)
    }

    func testDuplicateBackgroundEventHandlersJoinSameUnfinishedCycle() throws {
        let coordinator = BackgroundEventFinalizationCoordinator<Int>()
        var completionOrder: [Int] = []

        XCTAssertNil(coordinator.setCompletionHandler { completionOrder.append(1) })
        coordinator.begin(51)
        XCTAssertNil(coordinator.markEventsFinished())
        XCTAssertNil(coordinator.setCompletionHandler { completionOrder.append(2) })
        let joinedState = coordinator.stateSnapshot()
        XCTAssertTrue(joinedState.hasUnfinishedEventCycle)
        XCTAssertEqual(joinedState.pendingIDs, [51])

        let completion = try XCTUnwrap(coordinator.complete(51))
        completion()

        XCTAssertEqual(completionOrder, [1, 2])
        XCTAssertTrue(coordinator.stateSnapshot().isIdle)
    }

    func testOwnerRemovalCompletesOnceWhenSurvivingManifestNeedsProtectionRepair() throws {
        final class Fault: FileManager, @unchecked Sendable {
            var fail = false
            var repaired = false
            override func setAttributes(_ attributes: [FileAttributeKey: Any], ofItemAtPath path: String) throws {
                if fail {
                    fail = false
                    repaired = false
                    throw CocoaError(.fileWriteUnknown)
                }
                try super.setAttributes(attributes, ofItemAtPath: path)
                repaired = true
            }
        }
        for replay in [false, true] {
            let directory = try temporaryDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let files = Fault()
            let url = directory.appendingPathComponent("owners")
            let store = try FileBackgroundUploadTaskOwnershipStore(fileURL: url, fileManager: files)
            let events = BackgroundEventFinalizationCoordinator<Int>()
            var finished = 0
            XCTAssertNil(events.setCompletionHandler { finished += 1 })
            events.begin(1)
            XCTAssertNil(events.markEventsFinished())
            let response = try BatchResponseFixture.completion()
            let owner = BackgroundUploadTaskOwnership(taskID: 1, itemID: "file-1", receiverGeneration: "g1",
                                                       receiverBindingID: "synthetic", completion: response)
            if replay {
                try store.begin(owner)
            } else {
                try store.begin(.init(taskID: 1, itemID: "file-1", receiverGeneration: "g1", receiverBindingID: "synthetic"))
                try store.recordCompletion(response, forTaskID: 1)
            }
            try store.begin(.init(taskID: 2, itemID: "file-2", receiverGeneration: "g1", receiverBindingID: "synthetic"))
            let finalized = replay ? try XCTUnwrap(store.record(forTaskID: 1)) : owner
            files.fail = true
            store.beforeRemovalVerification = { throw CocoaError(.fileReadUnknown) }
            XCTAssertThrowsError(try store.removeFinalized(finalized) { events.complete(1)?() })
            XCTAssertFalse(files.fail)
            XCTAssertFalse(files.repaired)
            XCTAssertEqual(finished, 0)
            XCTAssertEqual(events.pendingIDsSnapshot(), [1])
            store.beforeRemovalVerification = nil
            XCTAssertEqual(try store.records().map(\.taskID), [2])
            XCTAssertTrue(files.repaired)
            XCTAssertEqual(try store.records().map(\.taskID), [2])
            XCTAssertEqual(finished, 1)
            XCTAssertTrue(events.stateSnapshot().isIdle)
            XCTAssertEqual(try FileBackgroundUploadTaskOwnershipStore(fileURL: url).records().map(\.taskID), [2])
        }
    }

    func testCompletionWriteRetriesAcrossBothSidesOfAtomicReplacement() throws {
        for after in [false, true] {
            let directory = try temporaryDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let url = directory.appendingPathComponent("owners")
            let owner = BackgroundUploadTaskOwnership(taskID: 1, itemID: "synthetic", receiverGeneration: "g1",
                                                      receiverBindingID: "binding")
            let store = try FileBackgroundUploadTaskOwnershipStore(fileURL: url)
            try store.begin(owner)
            let completion = try BatchResponseFixture.completion()
            store.completionWriteProbe = { point in
                if after == point { throw CocoaError(.fileWriteUnknown) }
            }
            XCTAssertThrowsError(try store.recordCompletion(completion, forTaskID: owner.taskID))
            let disk = try FileBackgroundUploadTaskOwnershipStore(fileURL: url)
            XCTAssertEqual(try disk.records().first?.completion, after ? completion : nil)
            XCTAssertFalse(try store.releaseAbsentOwner(owner))
            store.completionWriteProbe = nil
            try store.retryCompletions()
            XCTAssertEqual(try disk.records().first?.completion, completion)
            XCTAssertFalse(try disk.releaseAbsentOwner(owner))
        }
    }

    func testBackgroundTaskOwnershipLedgerSurvivesProcessRecreationUntilRemoval() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("background-task-ownership.json")
        let record = BackgroundUploadTaskOwnership(
            taskID: 73,
            itemID: "00000000000000000001-payload.json",
            receiverGeneration: "g1",
            receiverBindingID: "binding-a"
        )
        try FileBackgroundUploadTaskOwnershipStore(fileURL: fileURL).begin(record)

        let reopened = try FileBackgroundUploadTaskOwnershipStore(fileURL: fileURL)
        XCTAssertEqual(try reopened.records(), [record])
        let completion = try BatchResponseFixture.conflict(200)
        try reopened.recordCompletion(completion, forTaskID: record.taskID)

        let completed = try XCTUnwrap(
            FileBackgroundUploadTaskOwnershipStore(fileURL: fileURL)
                .record(forTaskID: record.taskID)
        )
        XCTAssertEqual(completed.completion, completion)
        try reopened.remove(taskID: record.taskID)
        XCTAssertTrue(
            try FileBackgroundUploadTaskOwnershipStore(fileURL: fileURL).records().isEmpty
        )
    }
}

private func temporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("HealthBridgeBackgroundOutboxUploadTests")
        .appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}
