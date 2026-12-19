import CryptoKit
import Foundation
import Network
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
#if canImport(ObjectiveC)
import ObjectiveC
#endif
@testable import HealthBridgeCompanionCore

final class ReceiverClientTests: XCTestCase {
    override func tearDown() {
        MockURLProtocol.requestHandler = nil
        super.tearDown()
    }

    func testForegroundSessionSeparatesShortProbesFromLongTransfers() {
        let configuration = ReceiverClient.foregroundSessionConfiguration()

        XCTAssertFalse(configuration.waitsForConnectivity)
        XCTAssertEqual(configuration.timeoutIntervalForRequest, 120)
        XCTAssertEqual(configuration.timeoutIntervalForResource, 3_600)
    }

    #if canImport(ObjectiveC)
    func testOwnedSessionReleasesDelegateWhenClientIsReleased() async throws {
        let released = expectation(description: "Owned session released its delegate")
        var client: ReceiverClient? = ReceiverClient()
        let session = try XCTUnwrap(Mirror(reflecting: try XCTUnwrap(client)).children
            .compactMap { $0.value as? URLSession }.first)
        defer { session.invalidateAndCancel() }
        try autoreleasepool {
            let delegate = try XCTUnwrap(session.delegate)
            objc_setAssociatedObject(
                delegate, Unmanaged.passUnretained(released).toOpaque(),
                ReceiverSessionReleaseObserver { released.fulfill() }, .OBJC_ASSOCIATION_RETAIN_NONATOMIC
            )
        }

        client = nil

        await fulfillment(of: [released], timeout: 5)
    }
    #endif

    func testInjectedSessionRemainsUsableAfterClientIsReleased() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        var client: ReceiverClient? = ReceiverClient(session: session)
        XCTAssertNotNil(client)
        client = nil
        MockURLProtocol.requestHandler = { request in
            MockURLProtocolResponse(
                response: try XCTUnwrap(HTTPURLResponse(
                    url: try XCTUnwrap(request.url), statusCode: 200, httpVersion: nil,
                    headerFields: ["Content-Type": "application/json"]
                )),
                body: Data()
            )
        }

        let (_, response) = try await session.data(from: XCTUnwrap(URL(string: "https://synthetic.example/health")))

        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
    }

    func testNutritionSupportRequiresRecognizedResponseHeaders() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let client = ReceiverClient(session: session)
        let cases: [([String: String], NutritionSupport)] = [
            (["Content-Type": "application/json", "Cache-Control": "no-store"], .supported),
            ([:], .unknown),
            (["Content-Type": "text/html", "Cache-Control": "no-store"], .unknown),
            (["Content-Type": "application/json"], .unknown),
            (["Content-Type": "application/json", "Cache-Control": "max-age=60"], .unknown),
            (["Content-Type": "application/json; charset=utf-8", "Cache-Control": "no-store"], .supported),
            (["Content-Type": "Application/JSON ; Charset = \"UTF-8\"",
              "Cache-Control": "private, NO-STORE, max-age=0"], .supported),
            (["Content-Type": "application/json; charset=utf-8; charset=utf-8", "Cache-Control": "no-store"], .unknown),
            (["Content-Type": "application/json; charset=utf-8; CHARSET=ascii", "Cache-Control": "no-store"], .unknown),
            (["Content-Type": "application/json; charset=ascii", "Cache-Control": "no-store"], .unknown),
            (["Content-Type": "application/json; profile=x", "Cache-Control": "no-store"], .unknown),
            (["Content-Type": "application/json; charset=\"utf-8", "Cache-Control": "no-store"], .unknown),
            (["Content-Type": "application/json; charset=utf-8;", "Cache-Control": "no-store"], .unknown),
            (["Content-Type": "application/json, application/json", "Cache-Control": "no-store"], .unknown),
            (["Content-Type": "application/json", "Cache-Control": "x-no-store, no-store=1"], .unknown),
            (["Content-Type": "application/json", "Cache-Control": "private=\"a,no-store,b\""], .unknown),
            (["Content-Type": "application/json", "Cache-Control": "no-store, ext=\"unfinished"], .unknown),
            (["Content-Type": "application/json", "Cache-Control": "ext=\"a\\\",no-store,b\""], .unknown),
            (["Content-Type": "application/json", "Cache-Control": "ext=\"a,b\", no-store"], .supported),
        ]
        for (headers, expected) in cases {
            MockURLProtocol.requestHandler = { request in
                XCTAssertEqual(request.httpMethod, "GET")
                XCTAssertEqual(request.url?.absoluteString, "https://synthetic.example/v1/capabilities")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-token")
                XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalCacheData)
                return MockURLProtocolResponse(
                    response: try XCTUnwrap(HTTPURLResponse(
                        url: try XCTUnwrap(request.url), statusCode: 200, httpVersion: nil,
                        headerFields: headers
                    )),
                    body: Data("""
                    {"schema_id":"health_bridge.receiver_capabilities.v1",
                     "batch_schema_id":"health_bridge.batch.v1","nutrition_supported":true}
                    """.utf8)
                )
            }
            let support = await client.nutritionSupport(
                forBatchURL: try XCTUnwrap(URL(string: "https://synthetic.example/v1/batches?drop=true#drop")),
                bearerToken: "synthetic-token"
            )
            XCTAssertEqual(support, expected, "\(headers)")
        }
    }

    func testReceiverRejectsSameOriginRedirects() async throws {
        for status in [301, 302, 307, 308] {
            let ready = expectation(description: "Redirect receiver ready")
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            let listener = try NWListener(using: parameters)
            defer { listener.cancel() }
            let queue = DispatchQueue(label: "direct-redirect-loopback")
            let receiver = RedirectReceiver(status: status)
            listener.stateUpdateHandler = { state in
                if case .ready = state { ready.fulfill() }
            }
            listener.newConnectionHandler = { connection in
                connection.start(queue: queue)
                receiver.reply(to: connection)
            }
            listener.start(queue: queue)
            await fulfillment(of: [ready], timeout: 5)
            let port = try XCTUnwrap(listener.port)
            let origin = "http://127.0.0.1:\(port.rawValue)"
            let batch = try XCTUnwrap(URL(string: origin + "/mount/v1/batches"))
            let handoff = try XCTUnwrap(URL(string: origin + "/handoff"))
            let pending = ReceiverPendingPairing(
                label: "Synthetic", receiverURLString: batch.absoluteString,
                redeemURLString: handoff.absoluteString, invitationSecret: nil,
                invitationCode: "ABCDE-FGHJK-MNPQR", installationID: syntheticInstallationID,
                deviceCredential: syntheticDeviceCredential, platform: "ios"
            )
            let injected = URLSession(configuration: .ephemeral)
            defer { injected.invalidateAndCancel() }
            let client = status == 307 ? ReceiverClient() : ReceiverClient(session: injected)

            do {
                _ = try await client.healthCheck(forBatchURL: batch)
                XCTFail("Redirected health must not establish reachability")
            } catch ReceiverClientError.unsuccessfulStatusCode(let code, _) {
                XCTAssertEqual(code, status)
            }
            XCTAssertEqual(receiver.takePaths(), ["/mount/health"])

            let support = await client.nutritionSupport(forBatchURL: batch, bearerToken: "synthetic")
            XCTAssertEqual(support, .unknown)
            XCTAssertEqual(receiver.takePaths(), ["/mount/v1/capabilities"])

            do {
                _ = try await client.redeem(pendingPairing: pending)
                XCTFail("Redemption must stop at the redirect")
            } catch {
                XCTAssertEqual(error as? ReceiverPairingRedeemError, .unsuccessfulStatusCode(status))
            }
            XCTAssertEqual(receiver.takePaths(), ["/handoff"])

            do {
                let payload = try HealthBridgeBatchEncoder().encode(Todo7SwiftCharacterizationTests.syntheticBatch)
                _ = try await client.upload(payload, to: batch, bearerToken: "synthetic")
                XCTFail("Batch acceptance cannot follow a redirect")
            } catch ReceiverClientError.unsuccessfulStatusCode(let code, let body) {
                XCTAssertEqual(code, status)
                XCTAssertTrue(body.isEmpty)
            }
            XCTAssertEqual(receiver.takePaths(), ["/mount/v1/batches"])
        }
    }

    func testUploadRequiresDirectReceiverReceiptAndDiscardsRejectedBodies() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let client = ReceiverClient(session: session)
        let batch = try XCTUnwrap(URL(string: "https://synthetic.example/mount/v1/batches"))
        let health = ReceiverClient.healthURL(forBatchURL: batch)
        let other = try XCTUnwrap(URL(string: "https://other.example/mount/v1/batches"))
        let json = "application/json"
        let receipt = BatchResponseFixture.receipt
        let payload = try HealthBridgeBatchEncoder().encode(Todo7SwiftCharacterizationTests.syntheticBatch)
        let jsonText = String(decoding: receipt, as: UTF8.self)
        let sleep = try BatchResponseFixture.sleepPayload(resets: ["v2:1"])
        let conflict = Data(#"{"error":"sleep_baseline_reset_epoch_conflict","minimum_reset_epoch":2}"#.utf8)
        let cases: [(URL, Int, String?, Data)] = [
            (batch, 200, "text/html", BatchResponseFixture.portal), (batch, 200, json, receipt),
            (batch, 401, json, receipt), (batch, 403, json, receipt), (batch, 503, json, receipt),
            (batch, 204, json, receipt), (health, 202, json, receipt), (other, 202, json, receipt),
            (batch, 202, "text/html", receipt), (batch, 202, nil, receipt),
            (batch, 409, "text/html", conflict), (health, 409, json, conflict),
            (batch, 409, json, conflict.dropLast() + Data(",}".utf8)),
            (batch, 409, json, conflict + Data(repeating: 32, count: 65_536)),
            (batch, 202, json, Data(jsonText.replacingOccurrences(of: ":1", with: ":0").utf8)),
            (batch, 202, json, Data(jsonText.replacingOccurrences(of: "sample_count\":1", with: "sample_count\":2").utf8)),
            (batch, 202, json, receipt.dropLast() + Data(",}".utf8)),
            (batch, 202, json, receipt.dropLast() + Data(#","status":"succeeded"}"#.utf8)),
            (batch, 202, json, Data()), (batch, 202, json, BatchResponseFixture.portal),
            (batch, 202, json, Data(#"{"status":"succeeded","source":"receiver"}"#.utf8)),
            (batch, 202, json, Data(jsonText.replacingOccurrences(of: "succeeded", with: "failed").utf8)),
            (batch, 202, json, Data(jsonText.replacingOccurrences(of: "receiver", with: "other").utf8)),
            (batch, 202, json, try XCTUnwrap(jsonText.data(using: .utf16))),
            (batch, 202, json, receipt + Data(repeating: 32, count: 65_536))
        ]
        for (url, status, mime, body) in cases {
            MockURLProtocol.requestHandler = { _ in
                MockURLProtocolResponse(response: try XCTUnwrap(HTTPURLResponse(
                    url: url, statusCode: status, httpVersion: nil,
                    headerFields: mime.map { ["Content-Type": $0] }
                )), body: body)
            }
            for bounded in [false, true] {
                do {
                    _ = try await client.upload(
                        status == 409 ? sleep : payload, to: batch, bearerToken: "synthetic",
                        deadline: bounded ? .now.advanced(by: .seconds(5)) : nil
                    )
                    XCTFail("An invalid response must not grant batch acceptance")
                } catch ReceiverClientError.unsuccessfulStatusCode(let code, let bytes) {
                    XCTAssertEqual(code, status)
                    XCTAssertTrue(bytes.isEmpty)
                }
            }
        }
    }

    func testInlineRejectsNonBatchPathBeforeSending() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        MockURLProtocol.requestHandler = { _ in
            XCTFail("No upload should leave the app")
            throw URLError(.badServerResponse)
        }
        do {
            _ = try await ReceiverClient(session: session).upload(
                Data(), to: XCTUnwrap(URL(string: "https://receiver.example.test/health")), bearerToken: "synthetic"
            )
            XCTFail("Unexpected acceptance")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .badURL)
        }
    }

    func testInlineCancelsOnFirstOverflowByteWithoutWaitingForEOF() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let client = ReceiverClient(session: session)
        let url = try XCTUnwrap(URL(string: "https://receiver.example.test/mount/v1/batches/"))
        let payload = try HealthBridgeBatchEncoder().encode(Todo7SwiftCharacterizationTests.syntheticBatch)
        let receipt = BatchResponseFixture.receipt
        let limit = receipt + Data(repeating: 32, count: 65_536 - receipt.count)
        let response = try XCTUnwrap(HTTPURLResponse(
            url: url, statusCode: 202, httpVersion: nil, headerFields: ["Content-Type": "application/json; charset=utf-8"]
        ))
        MockURLProtocol.requestHandler = { _ in MockURLProtocolResponse(response: response, body: limit) }
        _ = try await client.upload(payload, to: url, bearerToken: "synthetic")

        let cancelled = expectation(description: "Oversized upload response cancelled")
        MockURLProtocol.requestHandler = { _ in
            MockURLProtocolResponse(response: response, body: limit + Data([32]), holdUntilCancelled: cancelled)
        }
        do {
            _ = try await client.upload(payload, to: url, bearerToken: "synthetic", deadline: .now.advanced(by: .seconds(5)))
            XCTFail("A valid prefix cannot authorize an oversized response")
        } catch ReceiverClientError.unsuccessfulStatusCode(let status, let body) {
            XCTAssertEqual(status, 202)
            XCTAssertTrue(body.isEmpty)
        }
        await fulfillment(of: [cancelled], timeout: 2)
    }

    func testDistinctReceiptCountsOnDuplicateRecordsAndReplay() async throws {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        let data = try Data(contentsOf: root.appendingPathComponent("fixtures/health_bridge_batch_v1.synthetic.json"))
        var batch = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        for key in ["sources", "health_types", "samples", "workouts", "sleep_sessions", "deleted_records"] {
            let rows = try XCTUnwrap(batch[key] as? [[String: Any]])
            batch[key] = rows + rows
        }
        var sync = try XCTUnwrap(batch["sync"] as? [String: Any])
        let cursors = try XCTUnwrap(sync["cursors"] as? [[String: Any]])
        sync["cursors"] = cursors + cursors
        batch["sync"] = sync
        let payload = try JSONSerialization.data(withJSONObject: batch)
        let receipt = Data("""
            {"status":"succeeded","source":"receiver","source_count":2,"health_type_count":4,"sample_count":3,
             "workout_count":1,"sleep_session_count":1,"deleted_record_count":1,"sync_cursor_count":2}
            """.utf8)
        let url = try XCTUnwrap(URL(string: "https://receiver.example.test/a%2Fb/v1/batches/"))
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let client = ReceiverClient(session: session)
        MockURLProtocol.requestHandler = { request in
            MockURLProtocolResponse(response: try XCTUnwrap(HTTPURLResponse(
                url: XCTUnwrap(request.url), statusCode: 202, httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )), body: receipt)
        }
        for _ in 0..<2 {
            let result = try await client.upload(payload, to: url, bearerToken: "synthetic")
            XCTAssertEqual(result.statusCode, 202)
            XCTAssertTrue(try BatchResponseFixture.completion(body: receipt, originalURL: url, posted: payload).isAcceptedResponse)
        }
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: receipt) as? [String: Any])
        for key in fields.keys where key.hasSuffix("_count") {
            var wrong = fields
            wrong[key] = 99
            let mismatch = try JSONSerialization.data(withJSONObject: wrong)
            XCTAssertFalse(try BatchResponseFixture.completion(body: mismatch, posted: payload).isAcceptedResponse, key)
        }
    }

    func testUploadPostsBatchWithBearerTokenAndJSONContentType() async throws {
        let expectedBody = try HealthBridgeBatchEncoder().encode(Todo7SwiftCharacterizationTests.syntheticBatch)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        let session = URLSession(configuration: configuration)
        let client = ReceiverClient(session: session)

        MockURLProtocol.requestHandler = { request in
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-token")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
            XCTAssertEqual(request.httpBodyStream?.readAllData(), expectedBody)
            XCTAssertEqual(request.timeoutInterval, 120)
            return MockURLProtocolResponse(
                response: HTTPURLResponse(
                    url: try XCTUnwrap(request.url),
                    statusCode: 202,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "application/json"]
                )!,
                body: BatchResponseFixture.receipt
            )
        }

        let result = try await client.upload(
            expectedBody,
            to: try XCTUnwrap(URL(string: "http://127.0.0.1:8765/v1/batches")),
            bearerToken: "test-token"
        )

        XCTAssertEqual(result.statusCode, 202)
        XCTAssertTrue(result.responseBody.isEmpty)
    }

    func testHealthURLUsesReceiverOriginAndDropsBatchPathQueryAndFragment() throws {
        let batchURL = try XCTUnwrap(URL(string: "https://health.tailnet.example:8766/v1/batches?debug=true#section"))

        let healthURL = ReceiverClient.healthURL(forBatchURL: batchURL)

        XCTAssertEqual(healthURL.absoluteString, "https://health.tailnet.example:8766/health")
    }

    func testHealthURLKeepsPathPrefixBeforeBatchEndpoint() throws {
        let batchURL = try XCTUnwrap(
            URL(string: "https://health.tailnet.example:8766/api/health-bridge/v1/batches?debug=true#section")
        )

        let healthURL = ReceiverClient.healthURL(forBatchURL: batchURL)

        XCTAssertEqual(healthURL.absoluteString, "https://health.tailnet.example:8766/api/health-bridge/health")
    }

    func testHealthURLUsesOriginRootWhenBatchPathIsNotTheBatchEndpoint() throws {
        for batchURLString in [
            "https://health.tailnet.example:8766/custom/upload",
            "https://health.tailnet.example:8766/api/v1/batches/",
            "https://health.tailnet.example:8766/api/v1/batches-archive",
            "https://health.tailnet.example:8766",
        ] {
            let healthURL = ReceiverClient.healthURL(forBatchURL: try XCTUnwrap(URL(string: batchURLString)))

            XCTAssertEqual(healthURL.absoluteString, "https://health.tailnet.example:8766/health", batchURLString)
        }
    }

    func testHealthCheckKeepsPathPrefixBeforeBatchEndpoint() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        let client = ReceiverClient(session: URLSession(configuration: configuration))

        MockURLProtocol.requestHandler = { request in
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(
                request.url?.absoluteString,
                "https://health.tailnet.example:8766/api/health-bridge/health"
            )
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            return MockURLProtocolResponse(
                response: HTTPURLResponse(
                    url: try XCTUnwrap(request.url),
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "application/json"]
                )!,
                body: Data(#"{"status":"ok"}"#.utf8)
            )
        }

        let result = try await client.healthCheck(
            forBatchURL: try XCTUnwrap(
                URL(string: "https://health.tailnet.example:8766/api/health-bridge/v1/batches")
            )
        )

        XCTAssertEqual(result.statusCode, 200)
    }

    func testCapabilityDiscoveryKeepsPathPrefixBeforeBatchEndpoint() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let client = ReceiverClient(session: session)
        MockURLProtocol.requestHandler = { request in
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(
                request.url?.absoluteString,
                "https://synthetic.example/api/health-bridge/v1/capabilities"
            )
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-token")
            return MockURLProtocolResponse(
                response: try XCTUnwrap(HTTPURLResponse(
                    url: try XCTUnwrap(request.url), statusCode: 200, httpVersion: nil,
                    headerFields: ["Content-Type": "application/json", "Cache-Control": "no-store"]
                )),
                body: Data("""
                {"schema_id":"health_bridge.receiver_capabilities.v1",
                 "batch_schema_id":"health_bridge.batch.v1","nutrition_supported":true}
                """.utf8)
            )
        }

        let support = await client.nutritionSupport(
            forBatchURL: try XCTUnwrap(
                URL(string: "https://synthetic.example/api/health-bridge/v1/batches?drop=true#drop")
            ),
            bearerToken: "synthetic-token"
        )

        XCTAssertEqual(support, .supported)
    }

    func testDiscoveryUsesEncodedMountOrRootAndRequiresExactResponseURL() async throws {
        let client = makeClient()
        let origin = "https://synthetic.example:8443"
        for (path, prefix) in [("/a%2Fb/c%20d/v1/batches", "/a%2Fb/c%20d"), ("/other/upload", "")] {
            let batch = try XCTUnwrap(URL(string: origin + path + "?drop=yes#drop"))
            XCTAssertEqual(ReceiverClient.healthURL(forBatchURL: batch).absoluteString, origin + prefix + "/health")
            let target = origin + prefix + "/v1/capabilities"
            for responseURL in [target, target + "/other", "https://other.example/v1/capabilities"] {
                MockURLProtocol.requestHandler = { request in
                    XCTAssertEqual(request.url?.absoluteString, target)
                    XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic")
                    return MockURLProtocolResponse(
                        response: try XCTUnwrap(HTTPURLResponse(
                            url: try XCTUnwrap(URL(string: responseURL)), statusCode: 200, httpVersion: nil,
                            headerFields: ["Content-Type": "application/json; charset=UTF-8", "Cache-Control": "no-store"]
                        )),
                        body: Data("""
                        {"schema_id":"health_bridge.receiver_capabilities.v1",
                         "batch_schema_id":"health_bridge.batch.v1","nutrition_supported":false}
                        """.utf8)
                    )
                }
                let result = await client.nutritionSupport(forBatchURL: batch, bearerToken: "synthetic")
                XCTAssertEqual(result, responseURL == target ? .unsupported : .unknown)
            }
        }
    }

    func testHealthRejectsWebPagesButAllowsPlainOrEmptySuccess() async throws {
        let client = makeClient()
        let batch = try XCTUnwrap(URL(string: "https://synthetic.example/a%2Fb/c%20d/v1/batches"))
        let cases: [(String?, String, Bool)] = [
            ("text/plain", "ok", true), ("application/json", "", true),
            (nil, "ok", true), (nil, "", true),
            ("application/xhtml+xml", "", true),
            ("Application/XHTML+XML; charset=utf-8", "<?xml version=\"1.0\"?><html/>", false),
            ("application/xhtml+xml", "<div>private-page</div>", false),
            ("Text/HTML; charset=utf-8", "<div id='app'></div>", false),
            ("text/plain", " \n<!DOCTYPE html><html></html>", false),
            ("application/json", "\u{FEFF}<HTML lang='en'>", false),
            (nil, "<!-- proxy fallback --><html><body>Unavailable</body></html>", false),
            ("text/plain", "<!-- proxy fallback --><html><body>Unavailable</body></html>", false),
            ("text/plain", "\u{FEFF} <!-- proxy -->\n<!-- cached --> <!DOCTYPE html><HTML>", false),
            ("text/plain", "<!--" + String(repeating: " ", count: 600) + "--><html>", false),
            ("text/plain", String(repeating: " ", count: 512) + "<!DOCTYPE html><html>Unavailable</html>", false),
            (nil, String(repeating: "\u{FEFF}\t\n\u{2003}", count: 90) + "<HTmL>", false),
            ("text/plain", String(repeating: " ", count: 511) + "<!-- fallback -->", false),
            ("text/plain", String(repeating: "\u{FEFF} ", count: 300) + "ok", true),
            (nil, String(repeating: " ", count: 513), true),
            ("text/plain", "ok <!-- not a fallback page -->", true),
        ]
        for (type, body, valid) in cases {
            MockURLProtocol.requestHandler = { request in
                XCTAssertEqual(request.url?.absoluteString, "https://synthetic.example/a%2Fb/c%20d/health")
                XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
                return MockURLProtocolResponse(
                    response: try XCTUnwrap(HTTPURLResponse(
                        url: try XCTUnwrap(request.url), statusCode: 200, httpVersion: nil,
                        headerFields: type.map { ["Content-Type": $0] }
                    )), body: Data(body.utf8)
                )
            }
            do {
                _ = try await client.healthCheck(forBatchURL: batch)
                XCTAssertTrue(valid, "Unexpected health success: \(body.prefix(80))")
            } catch {
                XCTAssertFalse(valid)
                XCTAssertEqual((error as? URLError)?.code, .cannotParseResponse)
            }
        }
    }

    func testHealthCheckUsesGetWithoutBearerToken() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        let client = ReceiverClient(session: URLSession(configuration: configuration))

        MockURLProtocol.requestHandler = { request in
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.url?.absoluteString, "https://health.tailnet.example:8766/health")
            XCTAssertEqual(request.timeoutInterval, 5)
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            XCTAssertNil(request.httpBody)
            return MockURLProtocolResponse(
                response: HTTPURLResponse(
                    url: try XCTUnwrap(request.url),
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "application/json"]
                )!,
                body: Data(#"{"status":"ok"}"#.utf8)
            )
        }

        let result = try await client.healthCheck(
            forBatchURL: try XCTUnwrap(URL(string: "https://health.tailnet.example:8766/v1/batches"))
        )

        XCTAssertEqual(result.statusCode, 200)
        XCTAssertEqual(String(data: result.responseBody, encoding: .utf8), #"{"status":"ok"}"#)
    }

    func testUploadRejectsUnauthorizedResponsesWithoutRetainingBody() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        let client = ReceiverClient(session: URLSession(configuration: configuration))

        MockURLProtocol.requestHandler = { request in
            MockURLProtocolResponse(
                response: HTTPURLResponse(
                    url: try XCTUnwrap(request.url),
                    statusCode: 401,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "application/json"]
                )!,
                body: Data(#"{"detail":"bad receiver token"}"#.utf8)
            )
        }

        do {
            _ = try await client.upload(
                HealthBridgeBatchEncoder().encode(Todo7SwiftCharacterizationTests.syntheticBatch),
                to: try XCTUnwrap(URL(string: "http://127.0.0.1:8765/v1/batches")),
                bearerToken: "bad-token"
            )
            XCTFail("Expected unauthorized response to throw")
        } catch ReceiverClientError.unsuccessfulStatusCode(let statusCode, let responseBody) {
            XCTAssertEqual(statusCode, 401)
            XCTAssertTrue(responseBody.isEmpty)
            XCTAssertEqual(
                ReceiverClientError.unsuccessfulStatusCode(statusCode: statusCode, responseBody: responseBody).localizedDescription,
                "Receiver returned HTTP 401."
            )
        }
    }

    func testSleepConflictRequiresSubmittedOrderedResetAndUsableHigherFloor() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let client = ReceiverClient(session: session)
        let url = try XCTUnwrap(URL(string: "https://receiver.example.test/v1/batches"))
        let response = try XCTUnwrap(HTTPURLResponse(
            url: url, statusCode: 409, httpVersion: nil, headerFields: ["Content-Type": "application/json"]
        ))
        let reset = try BatchResponseFixture.sleepPayload(resets: ["v2:8"])
        let cases: [(Data, UInt64, Bool)] = try [
            (reset, 9, true), (reset, 200, true), (reset, 0, false), (reset, 7, false), (reset, 8, false),
            (reset, .max, false), (reset, .max - 1, false),
            (BatchResponseFixture.sleepPayload(resets: []), 9, false),
            (BatchResponseFixture.sleepPayload(resets: ["v2:0"]), 9, false),
            (BatchResponseFixture.sleepPayload(resets: ["v2:08"]), 9, false),
            (BatchResponseFixture.sleepPayload(resets: ["v2:+8"]), 9, false),
            (BatchResponseFixture.sleepPayload(resets: ["v2:18446744073709551616"]), 9, false),
            (BatchResponseFixture.sleepPayload(resets: ["v2:7", "v2:8"]), 9, false),
            (BatchResponseFixture.sleepPayload(resets: ["v2:8"], anchorSource: nil), 9, false),
            (BatchResponseFixture.sleepPayload(resets: ["v2:8"], source: HealthBridgeAppleHealthSource.phone(sourceKey: "synthetic.first"),
                                               anchorSource: "synthetic.other"), 9, false),
            (BatchResponseFixture.sleepPayload(resets: ["v2:8", "v2:8"]), 9, true)
        ]
        for (index, entry) in cases.enumerated() {
            let (payload, floor, valid) = entry
            let body = BatchResponseFixture.conflictBody(floor)
            MockURLProtocol.requestHandler = { _ in MockURLProtocolResponse(response: response, body: body) }
            do {
                _ = try await client.upload(payload, to: url, bearerToken: "synthetic")
                XCTFail("Conflict accepted as success")
            } catch let error as ReceiverClientError {
                XCTAssertEqual(error, valid ? .sleepBaselineResetEpochConflict(minimumResetEpoch: floor)
                    : .unsuccessfulStatusCode(statusCode: 409, responseBody: Data()), "inline case \(index)")
            }
            let completion = try BatchResponseFixture.completion(status: 409, body: body, posted: payload)
            let replay = try JSONDecoder().decode(
                BackgroundUploadTaskCompletion.self, from: JSONEncoder().encode(completion)
            )
            XCTAssertEqual(replay.sleepMinimumResetEpoch, valid ? floor : nil, "background case \(index)")
            let outcome = DirectUploadFinalizer.finish(
                descriptor: .init(itemID: "synthetic", receiverGeneration: "g1", receiverBindingID: "binding"),
                completion: replay, currentReceiverGeneration: "g1", currentReceiverBindingID: "binding",
                recoverSleepBaseline: { _, value in
                    XCTAssertTrue(valid)
                    XCTAssertEqual(value, floor)
                },
                retire: { _, _ in XCTFail("Conflict retired an item") }
            )
            XCTAssertEqual(outcome, valid ? .recovered : .retained)
        }
    }

    func testInlinePreflightsUnsupportedSourceMixturesBeforePOST() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let client = ReceiverClient(session: session)
        let url = try XCTUnwrap(URL(string: "https://receiver.example.test/v1/batches"))
        MockURLProtocol.requestHandler = { _ in
            XCTFail("A batch without a usable receipt expectation must not be sent")
            throw URLError(.badServerResponse)
        }
        let phone = HealthBridgeAppleHealthSource.legacyPhoneSourceKey + "."
        for suffix in [
            "00000000-0000-4000-8000-000000000002",
            "0x000000000040008000000000000002",
            "0000000_000040008000000000000002",
            "000000__000040008000000000000001"
        ] {
            let payload = try BatchResponseFixture.sleepPayload(
                resets: ["v2:8"],
                source: HealthBridgeAppleHealthSource.phone(sourceKey: phone + "00000000-0000-4000-8000-000000000001"),
                anchorSource: phone + suffix
            )
            XCTAssertThrowsError(try ReceiverBatchExpectation(payload: payload))
            do {
                _ = try await client.upload(payload, to: url, bearerToken: "synthetic")
                XCTFail("Unsupported source mixture was accepted")
            } catch let error as CocoaError {
                XCTAssertEqual(error.code, .coderInvalidValue)
            }
        }
    }

    func testPairedMixedSourceReceiptsUseBoundDistinctCounts() async throws {
        let legacy = HealthBridgeAppleHealthSource.legacyPhoneSourceKey
        let id = "00000000-0000-4000-8000-000000000001"
        let installation = legacy + "." + id
        let digest = SHA256.hash(data: Data("health-bridge-pairing:installation:\(id)".utf8))
        let canonical = legacy + "." + Data(digest).hexV1
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        let data = try Data(contentsOf: root.appendingPathComponent("fixtures/health_bridge_batch_v1.synthetic.json"))
        var batch = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        func duplicated(_ input: Any?) throws -> [[String: Any]] {
            try XCTUnwrap(input as? [[String: Any]]).flatMap { row in
                [legacy, installation, canonical].map { key in row.merging(["source_key": key]) { _, new in new } }
            }
        }
        for field in ["sources", "samples", "workouts", "sleep_sessions", "deleted_records"] {
            batch[field] = try duplicated(batch[field])
        }
        var sync = try XCTUnwrap(batch["sync"] as? [String: Any])
        sync["cursors"] = try duplicated(sync["cursors"])
        batch["sync"] = sync
        let payload = try JSONSerialization.data(withJSONObject: batch, options: [.sortedKeys])
        let unrelated = Data(String(decoding: payload, as: UTF8.self)
            .replacingOccurrences(of: id, with: "00000000-0000-4000-8000-000000000002").utf8)
        XCTAssertThrowsError(try ReceiverBatchExpectation(payload: unrelated))
        let receipt = Data("""
            {"status":"succeeded","source":"receiver","source_count":1,"health_type_count":4,"sample_count":3,
             "workout_count":1,"sleep_session_count":1,"deleted_record_count":1,"sync_cursor_count":1}
            """.utf8)
        let unbound = Data(String(decoding: receipt, as: UTF8.self)
            .replacingOccurrences(of: "source_count\":1", with: "source_count\":3").utf8)
        XCTAssertFalse(try BatchResponseFixture.completion(body: unbound, posted: payload).isAcceptedResponse)
        var variants = [("mixed", payload)]
        // Keep the canonical hash alongside each spelling so the identity must match.
        for (name, suffix) in [
            ("mixed-hex-prefix", "0x000000000040008000000000000001"),
            ("mixed-underscore", "0000000_000040008000000000000001")
        ] {
            let alias = String(decoding: payload, as: UTF8.self)
                .replacingOccurrences(of: installation, with: legacy + "." + suffix)
            variants.append((name, Data(alias.utf8)))
        }
        var noMetadata = batch
        noMetadata["samples"] = try XCTUnwrap(batch["samples"] as? [[String: Any]]).map { row in
            row.filter { $0.key != "metadata" }
        }
        variants.append(("mixed-no-metadata", try JSONSerialization.data(withJSONObject: noMetadata)))
        for category in ["blood_respiratory", "environmental", "fitness", "other", "provider_specific"] {
            var broader = batch
            var types = try XCTUnwrap(batch["health_types"] as? [[String: Any]])
            types[0]["category"] = category
            broader["health_types"] = types
            variants.append(("mixed-\(category)", try JSONSerialization.data(withJSONObject: broader)))
        }
        let expected = try ReceiverBatchExpectation(payload: payload).counts
        if let directory = ProcessInfo.processInfo.environment["HEALTH_BRIDGE_SYNTHETIC_REPLAY"] {
            let url = URL(fileURLWithPath: directory)
            for (name, bytes) in variants {
                try bytes.write(to: url.appendingPathComponent("\(name).json"), options: .withoutOverwriting)
            }
            try JSONEncoder().encode(expected).write(
                to: url.appendingPathComponent("mixed.counts.json"), options: .withoutOverwriting
            )
        }
        let url = try XCTUnwrap(URL(string: "https://receiver.example.test/v1/batches"))
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let client = ReceiverClient(session: session)
        MockURLProtocol.requestHandler = { _ in
            MockURLProtocolResponse(response: try XCTUnwrap(HTTPURLResponse(
                url: url, statusCode: 202, httpVersion: nil, headerFields: ["Content-Type": "application/json"]
            )), body: receipt)
        }
        for (name, bytes) in variants {
            XCTAssertEqual(try ReceiverBatchExpectation(payload: bytes).counts, expected, name)
            for _ in 0..<2 {
                XCTAssertTrue(try BatchResponseFixture.completion(body: receipt, posted: bytes).isAcceptedResponse, name)
                do {
                    let result = try await client.upload(bytes, to: url, bearerToken: "synthetic")
                    XCTAssertEqual(result.statusCode, 202, name)
                } catch {
                    XCTFail("Rejected a valid Receiver receipt for \(name)")
                }
            }
        }
    }

    func testReceiverClientErrorsHaveUserReadableDescriptions() {
        XCTAssertEqual(ReceiverClientError.emptyBearerToken.localizedDescription, "Bearer token is empty.")
        XCTAssertEqual(ReceiverClientError.nonHTTPResponse.localizedDescription, "Receiver returned a non-HTTP response.")
        XCTAssertEqual(
            ReceiverClientError.unsuccessfulStatusCode(
                statusCode: 422,
                responseBody: Data(#"{"detail":"Bearer synthetic-secret-value"}"#.utf8)
            ).localizedDescription,
            "Receiver returned HTTP 422."
        )
    }

    func testPairingRedeemErrorsExposeStableSecretFreeDiagnosticCodes() {
        XCTAssertEqual(ReceiverPairingRedeemError.nonHTTPResponse.diagnosticCode, "pairing_redeem_non_http_response")
        XCTAssertEqual(ReceiverPairingRedeemError.invitationInvalid.diagnosticCode, "pairing_redeem_invitation_invalid")
        XCTAssertEqual(ReceiverPairingRedeemError.unsuccessfulStatusCode(503).diagnosticCode, "pairing_redeem_http_503")
        XCTAssertEqual(ReceiverPairingRedeemError.unsuccessfulStatusCode(-1).diagnosticCode, "pairing_redeem_http_error")
        XCTAssertEqual(ReceiverPairingRedeemError.invalidResponse.diagnosticCode, "pairing_redeem_invalid_response")
        XCTAssertEqual(ReceiverPairingRedeemError.mismatchedReceiverURL.diagnosticCode, "pairing_redeem_receiver_url_mismatch")
        XCTAssertEqual(ReceiverPairingRedeemError.emptyBearerToken.diagnosticCode, "pairing_redeem_empty_device_credential")
    }

    func testInvitationCarriesExplicitMailboxIntentWithoutChangingDirectDefault() throws {
        let mailbox = try ReceiverPairingInvitation(
            jsonData: Data(mailboxInvitationJSON.utf8)
        )
        let direct = try ReceiverPairingInvitation(
            jsonData: Data(validInvitationJSON.utf8)
        )

        XCTAssertEqual(mailbox.transport, .mailbox)
        XCTAssertEqual(mailbox.mailboxProtocolVersion, 1)
        XCTAssertEqual(direct.transport, .direct)
        XCTAssertNil(direct.mailboxProtocolVersion)
    }

    func testRedeemInvitationPostsStagedCredentialAndInstallationWithoutAuthorization() async throws {
        let client = makeClient()
        let invitation = try ReceiverPairingInvitation(jsonData: Data(validInvitationJSON.utf8))
        let pending = syntheticPendingPairing(invitation: invitation)

        MockURLProtocol.requestHandler = { request in
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.url?.absoluteString, invitation.redeemURLString)
            XCTAssertEqual(request.timeoutInterval, 15)
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
            let body = try XCTUnwrap(request.httpBodyStream?.readAllData())
            let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: String])
            XCTAssertEqual(payload, [
                "invitation_secret": "hbi_synthetic_secret",
                "installation_id": syntheticInstallationID,
                "device_credential": syntheticDeviceCredential,
                "platform": "ios",
            ])
            return pairingCompletionResponse(for: request)
        }

        let credential = try await client.redeem(pendingPairing: pending)

        XCTAssertEqual(credential.receiverURLString, invitation.receiverURLString)
        XCTAssertEqual(credential.bearerToken, syntheticDeviceCredential)
        XCTAssertEqual(credential.label, "maintainer-iphone")
    }

    func testRedeemManualPairingPostsNormalizedCode() async throws {
        let client = makeClient()
        let manual = try ReceiverManualPairing(
            serverURLString: "https://health-bridge.example.test",
            invitationCode: "abcde fghjk mnpqr"
        )

        let pending = syntheticPendingPairing(manualPairing: manual)
        MockURLProtocol.requestHandler = { request in
            let body = try XCTUnwrap(request.httpBodyStream?.readAllData())
            let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: String])
            XCTAssertEqual(payload, [
                "invitation_code": "ABCDE-FGHJK-MNPQR",
                "installation_id": syntheticInstallationID,
                "device_credential": syntheticDeviceCredential,
                "platform": "ios",
            ])
            return pairingCompletionResponse(for: request)
        }

        let credential = try await client.redeem(pendingPairing: pending)

        XCTAssertEqual(credential.bearerToken, syntheticDeviceCredential)
    }

    func testRedeemManualPairingKeepsPathPrefixBeforeBatchEndpoint() async throws {
        let client = makeClient()
        let manual = try ReceiverManualPairing(
            serverURLString: "https://health-bridge.example.test/api/health-bridge/v1/batches",
            invitationCode: "abcde fghjk mnpqr"
        )

        let pending = syntheticPendingPairing(manualPairing: manual)
        MockURLProtocol.requestHandler = { request in
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(
                request.url?.absoluteString,
                "https://health-bridge.example.test/api/health-bridge/v1/pairing/redeem"
            )
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            return pairingCompletionResponse(
                for: request,
                receiverURL: "https://health-bridge.example.test/api/health-bridge/v1/batches"
            )
        }

        let credential = try await client.redeem(pendingPairing: pending)

        XCTAssertEqual(credential.bearerToken, syntheticDeviceCredential)
        XCTAssertEqual(
            credential.receiverURLString,
            "https://health-bridge.example.test/api/health-bridge/v1/batches"
        )
    }

    func testRedeemErrorDoesNotExposeResponseBody() async throws {
        let client = makeClient()
        let invitation = try ReceiverPairingInvitation(jsonData: Data(validInvitationJSON.utf8))
        let pending = syntheticPendingPairing(invitation: invitation)
        MockURLProtocol.requestHandler = { request in
            MockURLProtocolResponse(
                response: HTTPURLResponse(
                    url: try XCTUnwrap(request.url),
                    statusCode: 400,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "application/json"]
                )!,
                body: Data(#"{"error":"hbi_must_not_leak"}"#.utf8)
            )
        }

        do {
            _ = try await client.redeem(pendingPairing: pending)
            XCTFail("Expected pairing redeem failure")
        } catch let error as ReceiverPairingRedeemError {
            XCTAssertEqual(error, .unsuccessfulStatusCode(400))
            XCTAssertFalse(error.localizedDescription.contains("hbi_must_not_leak"))
        }
    }

    func testRedeemClassifiesOnlyExactServerInvalidInvitationAsDefinitive() async throws {
        let client = makeClient()
        let invitation = try ReceiverPairingInvitation(jsonData: Data(validInvitationJSON.utf8))
        let pending = syntheticPendingPairing(invitation: invitation)
        MockURLProtocol.requestHandler = { request in
            MockURLProtocolResponse(
                response: HTTPURLResponse(
                    url: try XCTUnwrap(request.url),
                    statusCode: 400,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "application/json"]
                )!,
                body: Data(#"{"error":"pairing_invitation_invalid"}"#.utf8)
            )
        }

        do {
            _ = try await client.redeem(pendingPairing: pending)
            XCTFail("Expected definitive invalid invitation")
        } catch let error as ReceiverPairingRedeemError {
            XCTAssertEqual(error, .invitationInvalid)
        }
    }

    func testRedeemRejectsMismatchedReceiverURL() async throws {
        let client = makeClient()
        let invitation = try ReceiverPairingInvitation(jsonData: Data(validInvitationJSON.utf8))
        let pending = syntheticPendingPairing(invitation: invitation)
        MockURLProtocol.requestHandler = { request in
            pairingCompletionResponse(
                for: request,
                receiverURL: "https://attacker.example/v1/batches"
            )
        }

        do {
            _ = try await client.redeem(pendingPairing: pending)
            XCTFail("Expected mismatched receiver URL")
        } catch let error as ReceiverPairingRedeemError {
            XCTAssertEqual(error, .mismatchedReceiverURL)
        }
    }

    func testPairingStateStoreStagesCredentialOnceAndReusesPendingTupleForSameInvitation() throws {
        let pendingStore = MemoryReceiverTokenStore()
        let installationStore = MemoryReceiverTokenStore()
        var generatedCredentials = [syntheticDeviceCredential, secondSyntheticDeviceCredential]
        let stateStore = ReceiverPairingStateStore(
            pendingStore: pendingStore,
            installationIDStore: installationStore,
            cancellationStore: MemoryReceiverTokenStore(),
            installationIDGenerator: { syntheticInstallationID },
            deviceCredentialGenerator: { generatedCredentials.removeFirst() }
        )
        let invitation = try ReceiverPairingInvitation(jsonData: Data(validInvitationJSON.utf8))

        let first = try stateStore.stage(invitation: invitation)
        let second = try stateStore.stage(invitation: invitation)

        XCTAssertEqual(first, second)
        XCTAssertEqual(first.installationID, syntheticInstallationID)
        XCTAssertEqual(first.deviceCredential, syntheticDeviceCredential)
        XCTAssertEqual(generatedCredentials, [secondSyntheticDeviceCredential])
        XCTAssertEqual(try stateStore.loadPending(), first)
        XCTAssertFalse(pendingStore.token.isEmpty)
        XCTAssertEqual(installationStore.token, syntheticInstallationID)
    }

    func testPairingStateStorePrivateResetClearsPendingAndCancellation() throws {
        let pendingStore = MemoryReceiverTokenStore()
        let installationStore = MemoryReceiverTokenStore()
        let cancellationStore = MemoryReceiverTokenStore()
        let stateStore = ReceiverPairingStateStore(
            pendingStore: pendingStore,
            installationIDStore: installationStore,
            cancellationStore: cancellationStore,
            installationIDGenerator: { syntheticInstallationID },
            deviceCredentialGenerator: { syntheticDeviceCredential }
        )
        let invitation = try ReceiverPairingInvitation(jsonData: Data(validInvitationJSON.utf8))
        _ = try stateStore.stage(invitation: invitation)
        try stateStore.beginPendingCancellation(expectedGeneration: "g1")

        try stateStore.resetPrivatePairingState()

        XCTAssertNil(try stateStore.loadPending())
        XCTAssertFalse(try stateStore.hasPendingCancellation())
        XCTAssertEqual(try stateStore.loadOrCreateInstallationID(), syntheticInstallationID)
    }

    func testPairingStateStorePrivateResetClearsUnreadablePending() throws {
        let pendingStore = MemoryReceiverTokenStore()
        let installationStore = MemoryReceiverTokenStore()
        let stateStore = ReceiverPairingStateStore(
            pendingStore: pendingStore,
            installationIDStore: installationStore,
            cancellationStore: MemoryReceiverTokenStore(),
            installationIDGenerator: { syntheticInstallationID }
        )
        let installationID = try stateStore.loadOrCreateInstallationID()
        try pendingStore.saveToken("synthetic-invalid-pending-json")
        try stateStore.beginPendingCancellation(expectedGeneration: "g1")

        try stateStore.resetPrivatePairingState()

        XCTAssertNil(try stateStore.loadPending())
        XCTAssertFalse(try stateStore.hasPendingCancellation())
        XCTAssertEqual(try stateStore.loadOrCreateInstallationID(), installationID)
    }

    func testPendingPairingDecoderRequiresExplicitMailboxIntent() throws {
        let base = """
        {
          "label": "synthetic-iphone",
          "receiverURLString": "https://health-bridge.example.test/v1/batches",
          "redeemURLString": "https://health-bridge.example.test/v1/pairing/redeem",
          "invitationSecret": "hbi_synthetic_secret",
          "installationID": "\(syntheticInstallationID)",
          "deviceCredential": "\(syntheticDeviceCredential)",
          "platform": "ios"
        }
        """
        func adding(_ fields: String) -> Data {
            Data(base.replacingOccurrences(of: "\n}", with: ",\n\(fields)\n}").utf8)
        }

        let implicitDirect = try JSONDecoder().decode(
            ReceiverPendingPairing.self,
            from: Data(base.utf8)
        )
        let explicitDirect = try JSONDecoder().decode(
            ReceiverPendingPairing.self,
            from: adding("  \"transport\": \"direct\"")
        )
        let explicitMailbox = try JSONDecoder().decode(
            ReceiverPendingPairing.self,
            from: adding("  \"transport\": \"mailbox\",\n  \"mailboxProtocolVersion\": 1")
        )

        XCTAssertEqual(implicitDirect.transport, .direct)
        XCTAssertEqual(explicitDirect.transport, .direct)
        XCTAssertEqual(explicitMailbox.transport, .mailbox)
        XCTAssertThrowsError(
            try JSONDecoder().decode(
                ReceiverPendingPairing.self,
                from: adding("  \"mailboxProtocolVersion\": 1")
            )
        )
        XCTAssertThrowsError(
            try JSONDecoder().decode(
                ReceiverPendingPairing.self,
                from: adding("  \"transport\": \"direct\",\n  \"mailboxProtocolVersion\": 1")
            )
        )
        XCTAssertThrowsError(
            try JSONDecoder().decode(
                ReceiverPendingPairing.self,
                from: adding("  \"transport\": \"mailbox\",\n  \"mailboxProtocolVersion\": 2")
            )
        )
    }

    func testNewMailboxPendingRecordSupportsImmediatePhysicalDowngrade() throws {
        let pending = ReceiverPendingPairing(
            label: "synthetic-iphone",
            receiverURLString: "https://health-bridge.example.test/v1/batches",
            redeemURLString: "https://health-bridge.example.test/v1/pairing/redeem",
            invitationSecret: "hbi_synthetic_secret",
            invitationCode: nil,
            installationID: syntheticInstallationID,
            deviceCredential: syntheticDeviceCredential,
            platform: "ios",
            transport: .mailbox
        )

        let encoded = try JSONEncoder().encode(pending)
        let rollbackFixture = try XCTUnwrap(
            JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        )

        XCTAssertEqual(rollbackFixture["transport"] as? String, "mailbox")
        XCTAssertEqual(rollbackFixture["mailboxProtocolVersion"] as? Int, 1)
    }

    func testPairingStateStoreRejectsImplicitReplacementByDifferentInvitation() throws {
        let pendingStore = MemoryReceiverTokenStore()
        let stateStore = ReceiverPairingStateStore(
            pendingStore: pendingStore,
            installationIDStore: MemoryReceiverTokenStore(),
            cancellationStore: MemoryReceiverTokenStore(),
            installationIDGenerator: { syntheticInstallationID },
            deviceCredentialGenerator: { syntheticDeviceCredential }
        )
        let firstInvitation = try ReceiverPairingInvitation(jsonData: Data(validInvitationJSON.utf8))
        let secondInvitation = try ReceiverPairingInvitation(
            jsonData: Data(
                validInvitationJSON.replacingOccurrences(
                    of: "hbi_synthetic_secret",
                    with: "hbi_different_synthetic_secret"
                ).utf8
            )
        )
        let firstPending = try stateStore.stage(invitation: firstInvitation)

        XCTAssertThrowsError(try stateStore.stage(invitation: secondInvitation)) { error in
            XCTAssertEqual(error as? ReceiverPairingStateError, .pendingPairingConflict)
        }
        XCTAssertEqual(try stateStore.loadPending(), firstPending)
    }

    @MainActor
    func testPairingCoordinatorMatchesOnlyExactPendingInvitation() throws {
        let stateStore = ReceiverPairingStateStore(
            pendingStore: MemoryReceiverTokenStore(),
            installationIDStore: MemoryReceiverTokenStore(),
            cancellationStore: MemoryReceiverTokenStore(),
            installationIDGenerator: { syntheticInstallationID },
            deviceCredentialGenerator: { syntheticDeviceCredential }
        )
        let suiteName = "PairingCoordinatorPendingMatchTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let coordinator = ReceiverPairingCoordinator(
            client: makeClient(),
            stateStore: stateStore,
            settingsStore: ReceiverSettingsStore(
                userDefaults: defaults,
                tokenStore: MemoryReceiverTokenStore()
            )
        )
        let firstInvitation = try ReceiverPairingInvitation(jsonData: Data(validInvitationJSON.utf8))
        let secondInvitation = try ReceiverPairingInvitation(
            jsonData: Data(
                validInvitationJSON.replacingOccurrences(
                    of: "hbi_synthetic_secret",
                    with: "hbi_different_synthetic_secret"
                ).utf8
            )
        )

        XCTAssertFalse(try coordinator.pendingPairingMatches(firstInvitation))
        _ = try stateStore.stage(invitation: firstInvitation)
        XCTAssertTrue(try coordinator.pendingPairingMatches(firstInvitation))
        XCTAssertFalse(try coordinator.pendingPairingMatches(secondInvitation))
    }

    @MainActor
    func testMailboxKeyLossReportsExactPreNetworkFailureWithoutRedeeming() async throws {
        let stateStore = ReceiverPairingStateStore(
            pendingStore: MemoryReceiverTokenStore(),
            installationIDStore: MemoryReceiverTokenStore(),
            cancellationStore: MemoryReceiverTokenStore(),
            installationIDGenerator: { syntheticInstallationID },
            deviceCredentialGenerator: { syntheticDeviceCredential }
        )
        let suiteName = "PairingMailboxPreflightTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let keychain = RepairSyntheticMailboxKeychain()
        let mailboxKeyStore = MailboxKeyStore(
            service: repairService(),
            keychain: keychain
        )
        _ = try mailboxKeyStore.loadOrCreate()
        keychain.removePrivateIdentityAndMarker()
        var redemptionRequestCount = 0
        MockURLProtocol.requestHandler = { request in
            redemptionRequestCount += 1
            return pairingCompletionResponse(for: request)
        }
        let queue = try pairingQueue()
        _ = try stateStore.loadOrCreateInstallationID()
        let coordinator = ReceiverPairingCoordinator(
            client: makeClient(),
            stateStore: stateStore,
            settingsStore: ReceiverSettingsStore(
                userDefaults: defaults,
                tokenStore: MemoryReceiverTokenStore()
            ),
            observationOutbox: { queue }, mailboxKeyStore: mailboxKeyStore
        )
        let invitation = try ReceiverPairingInvitation(
            jsonData: Data(mailboxInvitationJSON.utf8)
        )

        do {
            _ = try await coordinator.pair(invitation: invitation)
            XCTFail("Expected mailbox-key preflight failure")
        } catch {
            XCTAssertEqual(
                error as? ReceiverPairingPreflightError,
                .mailboxKey(.keyMaterialLost)
            )
        }

        XCTAssertEqual(redemptionRequestCount, 0)
        XCTAssertNotNil(try stateStore.loadPending())
        XCTAssertTrue(try ReceiverSettingsStore(
            userDefaults: defaults,
            tokenStore: MemoryReceiverTokenStore()
        ).receiverSettingsAreCleared())
    }

    @MainActor
    func testPairingCoordinatorRecoversSamePendingCredentialAfterResponseLoss() async throws {
        let pendingStore = MemoryReceiverTokenStore()
        let stateStore = ReceiverPairingStateStore(
            pendingStore: pendingStore,
            installationIDStore: MemoryReceiverTokenStore(),
            cancellationStore: MemoryReceiverTokenStore(),
            installationIDGenerator: { syntheticInstallationID },
            deviceCredentialGenerator: { syntheticDeviceCredential }
        )
        let suiteName = "PairingCoordinatorTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let activeStore = MemoryReceiverTokenStore()
        let settingsStore = ReceiverSettingsStore(userDefaults: defaults, tokenStore: activeStore)
        try settingsStore.save(
            receiverURLString: "https://old.example/v1/batches",
            bearerToken: "old-synthetic-token"
        )
        let queue = try pairingQueue()
        _ = try stateStore.loadOrCreateInstallationID()
        let coordinator = ReceiverPairingCoordinator(
            client: makeClient(),
            stateStore: stateStore,
            settingsStore: settingsStore, observationOutbox: { queue }
        )
        let explicit = validInvitationJSON
            .replacingOccurrences(of: "/v1/batches", with: "/nested/a%2Fb/v1/batches")
            .replacingOccurrences(of: "/v1/pairing/redeem", with: "/legacy/redeem?keep=1")
        let invitation = try ReceiverPairingInvitation(jsonData: Data(explicit.utf8))
        let redeem = "https://health-bridge.example.test/legacy/redeem?keep=1"
        MockURLProtocol.requestHandler = { request in
            XCTAssertEqual(request.url?.absoluteString, redeem)
            throw URLError(.networkConnectionLost)
        }

        do {
            _ = try await coordinator.pair(invitation: invitation)
            XCTFail("Expected response loss")
        } catch {}

        let pendingAfterLoss = try XCTUnwrap(stateStore.loadPending())
        XCTAssertEqual(pendingAfterLoss.deviceCredential, syntheticDeviceCredential)
        XCTAssertEqual(try settingsStore.loadBearerToken(), "old-synthetic-token")
        XCTAssertEqual(settingsStore.receiverURLString, "https://old.example/v1/batches")
        XCTAssertEqual(settingsStore.receiverSettingsGeneration, 1)

        XCTAssertEqual(pendingAfterLoss.redeemURLString, redeem)
        XCTAssertEqual(pendingAfterLoss.receiverURLString, "https://health-bridge.example.test/nested/a%2Fb/v1/batches")
        MockURLProtocol.requestHandler = { request in
            XCTAssertEqual(request.url?.absoluteString, redeem)
            return pairingCompletionResponse(for: request, receiverURL: invitation.receiverURLString)
        }
        let recovered = try await coordinator.resumePendingPairing()

        XCTAssertEqual(recovered?.bearerToken, syntheticDeviceCredential)
        XCTAssertNil(try stateStore.loadPending())
        XCTAssertEqual(try settingsStore.loadBearerToken(), syntheticDeviceCredential)
        XCTAssertEqual(settingsStore.receiverURLString, invitation.receiverURLString)
        XCTAssertEqual(settingsStore.receiverSettingsGeneration, 2)
    }

    @MainActor
    func testPairingCoordinatorReusesPendingTupleWhenSameInvitationIsTappedAfterResponseLoss() async throws {
        let pendingStore = MemoryReceiverTokenStore()
        var generatedCredentials = [syntheticDeviceCredential, secondSyntheticDeviceCredential]
        let stateStore = ReceiverPairingStateStore(
            pendingStore: pendingStore,
            installationIDStore: MemoryReceiverTokenStore(),
            cancellationStore: MemoryReceiverTokenStore(),
            installationIDGenerator: { syntheticInstallationID },
            deviceCredentialGenerator: { generatedCredentials.removeFirst() }
        )
        let suiteName = "PairingRetapTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settingsStore = ReceiverSettingsStore(
            userDefaults: defaults,
            tokenStore: MemoryReceiverTokenStore()
        )
        let queue = try pairingQueue()
        _ = try stateStore.loadOrCreateInstallationID()
        let coordinator = ReceiverPairingCoordinator(
            client: makeClient(),
            stateStore: stateStore,
            settingsStore: settingsStore, observationOutbox: { queue }
        )
        let invitation = try ReceiverPairingInvitation(jsonData: Data(validInvitationJSON.utf8))
        var submittedCredentials: [String] = []
        var shouldLoseResponse = true
        MockURLProtocol.requestHandler = { request in
            let body = try XCTUnwrap(request.httpBodyStream?.readAllData())
            let payload = try XCTUnwrap(
                JSONSerialization.jsonObject(with: body) as? [String: String]
            )
            submittedCredentials.append(try XCTUnwrap(payload["device_credential"]))
            if shouldLoseResponse {
                shouldLoseResponse = false
                throw URLError(.networkConnectionLost)
            }
            return pairingCompletionResponse(for: request)
        }

        do {
            _ = try await coordinator.pair(invitation: invitation)
            XCTFail("Expected response loss")
        } catch {}
        let recovered = try await coordinator.pair(invitation: invitation)

        XCTAssertEqual(
            submittedCredentials,
            [syntheticDeviceCredential, syntheticDeviceCredential]
        )
        XCTAssertEqual(generatedCredentials, [secondSyntheticDeviceCredential])
        XCTAssertEqual(recovered.bearerToken, syntheticDeviceCredential)
        XCTAssertNil(try stateStore.loadPending())
    }

    @MainActor
    func testPairingCoordinatorPreservesPendingAfterAmbiguousClientError() async throws {
        let pendingStore = MemoryReceiverTokenStore()
        let stateStore = ReceiverPairingStateStore(
            pendingStore: pendingStore,
            installationIDStore: MemoryReceiverTokenStore(),
            cancellationStore: MemoryReceiverTokenStore(),
            installationIDGenerator: { syntheticInstallationID },
            deviceCredentialGenerator: { syntheticDeviceCredential }
        )
        let suiteName = "PairingAmbiguousErrorTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let activeStore = MemoryReceiverTokenStore()
        let settingsStore = ReceiverSettingsStore(userDefaults: defaults, tokenStore: activeStore)
        try settingsStore.save(
            receiverURLString: "https://old.example/v1/batches",
            bearerToken: "old-synthetic-token"
        )
        let queue = try pairingQueue()
        _ = try stateStore.loadOrCreateInstallationID()
        let coordinator = ReceiverPairingCoordinator(
            client: makeClient(),
            stateStore: stateStore,
            settingsStore: settingsStore, observationOutbox: { queue }
        )
        let invitation = try ReceiverPairingInvitation(jsonData: Data(validInvitationJSON.utf8))
        MockURLProtocol.requestHandler = { request in
            MockURLProtocolResponse(
                response: HTTPURLResponse(
                    url: try XCTUnwrap(request.url),
                    statusCode: 408,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "application/json"]
                )!,
                body: Data(#"{"error":"proxy_timeout"}"#.utf8)
            )
        }

        do {
            _ = try await coordinator.pair(invitation: invitation)
            XCTFail("Expected ambiguous pairing failure")
        } catch let error as ReceiverPairingRedeemError {
            XCTAssertEqual(error, .unsuccessfulStatusCode(408))
        }

        XCTAssertNotNil(try stateStore.loadPending())
        XCTAssertEqual(settingsStore.receiverURLString, "https://old.example/v1/batches")
        XCTAssertEqual(try settingsStore.loadBearerToken(), "old-synthetic-token")
    }

    @MainActor
    func testDelayedPairingCompletionCannotRestoreSettingsAfterDisconnect() async throws {
        let stateStore = ReceiverPairingStateStore(
            pendingStore: MemoryReceiverTokenStore(),
            installationIDStore: MemoryReceiverTokenStore(),
            cancellationStore: MemoryReceiverTokenStore(),
            installationIDGenerator: { syntheticInstallationID },
            deviceCredentialGenerator: { syntheticDeviceCredential }
        )
        let suiteName = "PairingDisconnectBarrierTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settingsStore = ReceiverSettingsStore(
            userDefaults: defaults,
            tokenStore: MemoryReceiverTokenStore()
        )
        try settingsStore.save(
            receiverURLString: "https://old.example/v1/batches",
            bearerToken: "old-synthetic-token"
        )
        let queue = try pairingQueue()
        _ = try stateStore.loadOrCreateInstallationID()
        let coordinator = ReceiverPairingCoordinator(
            client: makeClient(),
            stateStore: stateStore,
            settingsStore: settingsStore, observationOutbox: { queue }
        )
        let invitation = try ReceiverPairingInvitation(jsonData: Data(validInvitationJSON.utf8))
        let requestStarted = expectation(description: "pairing request started")
        let responseGate = DispatchSemaphore(value: 0)
        MockURLProtocol.requestHandler = { request in
            requestStarted.fulfill()
            _ = responseGate.wait(timeout: .now() + 2)
            return pairingCompletionResponse(for: request)
        }

        let pairingTask = Task {
            try await coordinator.pair(invitation: invitation)
        }
        await fulfillment(of: [requestStarted], timeout: 1)
        try coordinator.cancelPendingPairing()
        responseGate.signal()
        _ = try? await pairingTask.value

        XCTAssertEqual(
            settingsStore.receiverURLString,
            ReceiverSettingsStore.defaultReceiverURLString
        )
        XCTAssertEqual(try settingsStore.loadBearerToken(), "")
        XCTAssertNil(try stateStore.loadPending())
    }

    @MainActor
    func testPairingCoordinatorCancellationPreventsLatePromotion() async throws {
        let pendingStore = MemoryReceiverTokenStore()
        let stateStore = ReceiverPairingStateStore(
            pendingStore: pendingStore,
            installationIDStore: MemoryReceiverTokenStore(),
            cancellationStore: MemoryReceiverTokenStore(),
            installationIDGenerator: { syntheticInstallationID },
            deviceCredentialGenerator: { syntheticDeviceCredential }
        )
        let suiteName = "PairingCancellationTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let activeStore = MemoryReceiverTokenStore()
        let settingsStore = ReceiverSettingsStore(userDefaults: defaults, tokenStore: activeStore)
        try settingsStore.save(
            receiverURLString: "https://old.example/v1/batches",
            bearerToken: "old-synthetic-token"
        )
        let queue = try pairingQueue()
        _ = try stateStore.loadOrCreateInstallationID()
        let coordinator = ReceiverPairingCoordinator(
            client: makeClient(),
            stateStore: stateStore,
            settingsStore: settingsStore, observationOutbox: { queue }
        )
        let invitation = try ReceiverPairingInvitation(jsonData: Data(validInvitationJSON.utf8))
        let requestStarted = expectation(description: "pairing request started")
        let responseGate = DispatchSemaphore(value: 0)
        let responseReleased = expectation(description: "pairing response released after cancellation")
        MockURLProtocol.requestHandler = { request in
            requestStarted.fulfill()
            guard responseGate.wait(timeout: .now() + 5) == .success else {
                XCTFail("Pairing response was never released")
                throw URLError(.timedOut)
            }
            responseReleased.fulfill()
            return pairingCompletionResponse(for: request)
        }

        let task = Task {
            try await coordinator.pair(invitation: invitation)
        }
        await fulfillment(of: [requestStarted], timeout: 5)
        task.cancel()
        responseGate.signal()
        await fulfillment(of: [responseReleased], timeout: 5)

        do {
            _ = try await task.value
            XCTFail("Expected pairing cancellation")
        } catch is CancellationError {
        } catch let error as URLError {
            XCTAssertEqual(error.code, .cancelled)
        }

        XCTAssertNotNil(try stateStore.loadPending())
        XCTAssertEqual(settingsStore.receiverURLString, "https://old.example/v1/batches")
        XCTAssertEqual(try settingsStore.loadBearerToken(), "old-synthetic-token")
    }

    @MainActor
    func testPersistedCancellationGeneration() throws {
        for newer in [false, true] {
            for withIntent in [false, true] {
                let suite = "CancellationGeneration.\(UUID())"
                let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
                defer { defaults.removePersistentDomain(forName: suite) }
                let active = MemoryReceiverTokenStore()
                let backup = MemoryReceiverTokenStore()
                let marker = MemoryReceiverTokenStore()
                let pending = MemoryReceiverTokenStore()
                func state() -> ReceiverPairingStateStore {
                    ReceiverPairingStateStore(
                        pendingStore: pending, installationIDStore: MemoryReceiverTokenStore(),
                        cancellationStore: marker
                    )
                }
                let settings = ReceiverSettingsStore(
                    userDefaults: defaults, tokenStore: active, preCutoverBackupStore: backup
                )
                for index in 1...7 {
                    try settings.save(receiverURLString: "https://receiver.example/v1/batches",
                                      bearerToken: "synthetic-\(index)")
                }
                XCTAssertEqual(settings.receiverSettingsGenerationToken, "g7")
                let writer = ReceiverPairingCoordinator(client: makeClient(), stateStore: state(), settingsStore: settings)
                XCTAssertThrowsError(try writer.beginPendingCancellation(expectedGeneration: "g6"))
                XCTAssertEqual(marker.token, "")
                XCTAssertNil(settings.terminalCancellationExpectedGeneration)
                try writer.beginPendingCancellation(expectedGeneration: "g7")
                XCTAssertEqual(marker.token, "generation:g7")
                XCTAssertEqual(settings.terminalCancellationExpectedGeneration, "g7")
                XCTAssertEqual(settings.receiverSettingsGenerationToken, "g7")

                // Seed independently to avoid accepting a coordinated encoder/decoder change.
                marker.token = "generation:g7"
                if !withIntent { try settings.finishTerminalCancellationIntent() }
                if newer {
                    try settings.save(receiverURLString: "https://next.example/v1/batches", bearerToken: "synthetic-8")
                }
                let reopened = ReceiverSettingsStore(
                    userDefaults: defaults, tokenStore: active, preCutoverBackupStore: backup
                )
                let reader = ReceiverPairingCoordinator(client: makeClient(), stateStore: state(), settingsStore: reopened)
                XCTAssertEqual(try state().pendingCancellationExpectedGeneration(), "g7")
                XCTAssertTrue(try reader.finishPendingCancellationIfNeeded())
                XCTAssertEqual(try reopened.loadBearerToken(), newer ? "synthetic-8" : "")
                XCTAssertEqual(reopened.receiverSettingsGenerationToken, "g8")
                XCTAssertEqual(marker.token, "")
                XCTAssertNil(reopened.terminalCancellationExpectedGeneration)

                marker.token = "cancel-requested"
                XCTAssertThrowsError(try reader.finishPendingCancellationIfNeeded()) { error in
                    XCTAssertEqual(error as? ReceiverPairingStateError, .legacyCancellationRequiresRetry)
                }
                XCTAssertEqual(marker.token, "cancel-requested")
                XCTAssertEqual(try reopened.loadBearerToken(), newer ? "synthetic-8" : "")
            }
        }
    }

    @MainActor
    func testCancellationWriteOrderAcrossRestart() throws {
        let order = ["intent", "marker", "active", "pending", "clear-marker", "clear-intent"]
        for fault in order + ["none"] {
            let suite = "CancellationOrder.\(UUID())"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let marker = MemoryReceiverTokenStore()
            let active = MemoryReceiverTokenStore()
            let backup = MemoryReceiverTokenStore()
            let pending = MemoryReceiverTokenStore()
            let installation = MemoryReceiverTokenStore()
            func state() -> ReceiverPairingStateStore {
                ReceiverPairingStateStore(
                    pendingStore: pending, installationIDStore: installation, cancellationStore: marker,
                    installationIDGenerator: { syntheticInstallationID },
                    deviceCredentialGenerator: { syntheticDeviceCredential }
                )
            }
            var writes: [String] = []
            func write(_ step: String) throws {
                writes.append(step)
                if step == fault { throw SyntheticPairingStoreError.saveFailed }
            }
            var durableIntent: String?
            let key = "receiverTerminalCancellationGeneration"
            let settings = ReceiverSettingsStore(
                userDefaults: defaults, tokenStore: active, preCutoverBackupStore: backup
            ) {
                let intent = defaults.string(forKey: key)
                do { try write(intent == nil ? "clear-intent" : "intent") } catch { return false }
                durableIntent = intent
                return true
            }
            try settings.save(receiverURLString: "https://receiver.example/v1/batches", bearerToken: "synthetic")
            _ = try state().stage(invitation: ReceiverPairingInvitation(jsonData: Data(validInvitationJSON.utf8)))
            active.beforeSave = { _ in try write("active") }
            pending.beforeSave = { _ in try write("pending") }
            marker.beforeSave = { try write($0.isEmpty ? "clear-marker" : "marker") }
            let writer = ReceiverPairingCoordinator(client: makeClient(), stateStore: state(), settingsStore: settings)
            if fault == "active" {
                XCTAssertThrowsError(try writer.cancelPendingPairing())
                XCTAssertEqual(try settings.loadBearerToken(), "synthetic")
                XCTAssertFalse(pending.token.isEmpty)
            } else {
                let outcome = try writer.cancelPendingPairing()
                let interrupted = ["pending", "clear-marker", "clear-intent"].contains(fault)
                XCTAssertEqual(outcome, interrupted ? .committedCleanupPending : .completed)
            }
            let stop = ["active", "pending", "clear-marker"].contains(fault) ? fault : "clear-intent"
            let end = try XCTUnwrap(order.firstIndex(of: stop))
            XCTAssertEqual(writes, order[...end].filter { fault != "marker" || $0 != "clear-marker" }, fault)
            active.beforeSave = nil
            pending.beforeSave = nil
            marker.beforeSave = nil
            defaults.set(durableIntent, forKey: key)
            let reopened = ReceiverSettingsStore(
                userDefaults: defaults, tokenStore: active, preCutoverBackupStore: backup
            )
            let reader = ReceiverPairingCoordinator(client: makeClient(), stateStore: state(), settingsStore: reopened)
            _ = try reader.finishPendingCancellationIfNeeded()
            XCTAssertEqual(try reopened.loadBearerToken(), "")
            XCTAssertFalse(try reader.hasPendingPairing())
            XCTAssertNil(reopened.terminalCancellationExpectedGeneration)
        }
    }

    @MainActor
    func testPairingCoordinatorBeginsDurableCancellationWithoutClearingState() throws {
        let stateStore = ReceiverPairingStateStore(
            pendingStore: MemoryReceiverTokenStore(),
            installationIDStore: MemoryReceiverTokenStore(),
            cancellationStore: MemoryReceiverTokenStore(),
            installationIDGenerator: { syntheticInstallationID },
            deviceCredentialGenerator: { syntheticDeviceCredential }
        )
        let suiteName = "PairingPreparedCancellationTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settingsStore = ReceiverSettingsStore(
            userDefaults: defaults,
            tokenStore: MemoryReceiverTokenStore()
        )
        try settingsStore.save(
            receiverURLString: "https://old.example/v1/batches",
            bearerToken: "old-synthetic-token"
        )
        let coordinator = ReceiverPairingCoordinator(
            client: makeClient(),
            stateStore: stateStore,
            settingsStore: settingsStore
        )
        let invitation = try ReceiverPairingInvitation(jsonData: Data(validInvitationJSON.utf8))
        _ = try stateStore.stage(invitation: invitation)
        let expectedGeneration = settingsStore.receiverSettingsGenerationToken

        try coordinator.beginPendingCancellation(expectedGeneration: expectedGeneration)

        XCTAssertTrue(try stateStore.hasPendingCancellation())
        XCTAssertEqual(settingsStore.terminalCancellationExpectedGeneration, expectedGeneration)
        XCTAssertNotNil(try stateStore.loadPending())
        XCTAssertEqual(settingsStore.receiverURLString, "https://old.example/v1/batches")
        XCTAssertEqual(try settingsStore.loadBearerToken(), "old-synthetic-token")
    }

    @MainActor
    func testPairingCoordinatorCompletesCancellationWhenKeychainMarkerWriteFails() throws {
        let cancellationStore = ToggleFailingReceiverTokenStore()
        let stateStore = ReceiverPairingStateStore(
            pendingStore: MemoryReceiverTokenStore(),
            installationIDStore: MemoryReceiverTokenStore(),
            cancellationStore: cancellationStore,
            installationIDGenerator: { syntheticInstallationID },
            deviceCredentialGenerator: { syntheticDeviceCredential }
        )
        let suiteName = "PairingMarkerFallbackTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settingsStore = ReceiverSettingsStore(
            userDefaults: defaults,
            tokenStore: MemoryReceiverTokenStore()
        )
        try settingsStore.save(
            receiverURLString: "https://old.example/v1/batches",
            bearerToken: "old-synthetic-token"
        )
        let coordinator = ReceiverPairingCoordinator(
            client: makeClient(),
            stateStore: stateStore,
            settingsStore: settingsStore
        )
        let invitation = try ReceiverPairingInvitation(jsonData: Data(validInvitationJSON.utf8))
        _ = try stateStore.stage(invitation: invitation)
        cancellationStore.shouldFail = true

        try coordinator.cancelPendingPairing()

        XCTAssertNil(try stateStore.loadPending())
        XCTAssertEqual(
            settingsStore.receiverURLString,
            ReceiverSettingsStore.defaultReceiverURLString
        )
        XCTAssertEqual(try settingsStore.loadBearerToken(), "")
        XCTAssertNil(settingsStore.terminalCancellationExpectedGeneration)
    }

    @MainActor
    func testPairingCoordinatorReportsCommittedCancellationWhenPendingCleanupFails() throws {
        let pendingStore = ToggleFailingReceiverTokenStore()
        let stateStore = ReceiverPairingStateStore(
            pendingStore: pendingStore,
            installationIDStore: MemoryReceiverTokenStore(),
            cancellationStore: MemoryReceiverTokenStore(),
            installationIDGenerator: { syntheticInstallationID },
            deviceCredentialGenerator: { syntheticDeviceCredential }
        )
        let suiteName = "PairingCommittedCleanupTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settingsStore = ReceiverSettingsStore(
            userDefaults: defaults,
            tokenStore: MemoryReceiverTokenStore()
        )
        try settingsStore.save(
            receiverURLString: "https://old.example/v1/batches",
            bearerToken: "old-synthetic-token"
        )
        let coordinator = ReceiverPairingCoordinator(
            client: makeClient(),
            stateStore: stateStore,
            settingsStore: settingsStore
        )
        let invitation = try ReceiverPairingInvitation(
            jsonData: Data(validInvitationJSON.utf8)
        )
        _ = try stateStore.stage(invitation: invitation)
        pendingStore.shouldFail = true

        let outcome = try coordinator.cancelPendingPairing()

        XCTAssertEqual(outcome, .committedCleanupPending)
        XCTAssertTrue(try stateStore.hasPendingCancellation())
        XCTAssertTrue(try settingsStore.receiverSettingsAreCleared())
        XCTAssertEqual(try settingsStore.loadBearerToken(), "")
    }

    @MainActor
    func testPairingCoordinatorReportsCommittedCancellationWhenFinalIntentCleanupIsNotDurable() throws {
        let stateStore = ReceiverPairingStateStore(
            pendingStore: MemoryReceiverTokenStore(),
            installationIDStore: MemoryReceiverTokenStore(),
            cancellationStore: MemoryReceiverTokenStore(),
            installationIDGenerator: { syntheticInstallationID },
            deviceCredentialGenerator: { syntheticDeviceCredential }
        )
        let suiteName = "PairingFinalIntentCleanupTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        var synchronizationCount = 0
        let settingsStore = ReceiverSettingsStore(
            userDefaults: defaults,
            tokenStore: MemoryReceiverTokenStore(),
            synchronize: {
                synchronizationCount += 1
                return synchronizationCount < 2
            }
        )
        try settingsStore.save(
            receiverURLString: "https://old.example/v1/batches",
            bearerToken: "old-synthetic-token"
        )
        let coordinator = ReceiverPairingCoordinator(
            client: makeClient(),
            stateStore: stateStore,
            settingsStore: settingsStore
        )

        let outcome = try coordinator.cancelPendingPairing()

        XCTAssertEqual(outcome, .committedCleanupPending)
        XCTAssertTrue(try settingsStore.receiverSettingsAreCleared())
        XCTAssertTrue(try coordinator.hasPendingCancellationRecovery())
    }

    @MainActor
    func testPairingCoordinatorCompletesDurableCancellationAfterClearFailure() async throws {
        let pendingStore = MemoryReceiverTokenStore()
        let cancellationStore = MemoryReceiverTokenStore()
        let stateStore = ReceiverPairingStateStore(
            pendingStore: pendingStore,
            installationIDStore: MemoryReceiverTokenStore(),
            cancellationStore: cancellationStore,
            installationIDGenerator: { syntheticInstallationID },
            deviceCredentialGenerator: { syntheticDeviceCredential }
        )
        let suiteName = "PairingDurableCancelTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let activeStore = ToggleFailingReceiverTokenStore()
        let settingsStore = ReceiverSettingsStore(userDefaults: defaults, tokenStore: activeStore)
        try settingsStore.save(
            receiverURLString: "https://old.example/v1/batches",
            bearerToken: "old-synthetic-token"
        )
        let coordinator = ReceiverPairingCoordinator(
            client: makeClient(),
            stateStore: stateStore,
            settingsStore: settingsStore
        )
        let invitation = try ReceiverPairingInvitation(jsonData: Data(validInvitationJSON.utf8))
        _ = try stateStore.stage(invitation: invitation)
        activeStore.shouldFail = true

        XCTAssertThrowsError(try coordinator.cancelPendingPairing())
        XCTAssertTrue(try stateStore.hasPendingCancellation())
        XCTAssertNotNil(try stateStore.loadPending())
        XCTAssertEqual(settingsStore.receiverURLString, "https://old.example/v1/batches")
        activeStore.shouldFail = false
        XCTAssertEqual(try settingsStore.loadBearerToken(), "old-synthetic-token")

        let recoveryBarrier = ReceiverConnectionTerminalBarrier()
        var recoveryEvents: [String] = []
        let recovered = try await recoveryBarrier.perform(
            closeAdmission: { recoveryEvents.append("close") },
            invalidateGeneration: {
                recoveryEvents.append("preserve-generation")
                return settingsStore.receiverSettingsGenerationToken
            },
            cancelAndAwaitPairing: { recoveryEvents.append("pairing") },
            cancelAndAwaitForegroundPayloads: { recoveryEvents.append("foreground") },
            drainBackgroundPayloads: {
                recoveryEvents.append("background")
                return true
            },
            commit: { expectedGeneration in
                recoveryEvents.append("recover")
                return try await coordinator.resumePendingPairing(
                    expectedGeneration: expectedGeneration
                )
            }
        )

        XCTAssertNil(recovered)
        XCTAssertEqual(
            recoveryEvents,
            [
                "close",
                "preserve-generation",
                "pairing",
                "foreground",
                "background",
                "recover",
            ]
        )
        XCTAssertFalse(try stateStore.hasPendingCancellation())
        XCTAssertNil(try stateStore.loadPending())
        XCTAssertEqual(
            settingsStore.receiverURLString,
            ReceiverSettingsStore.defaultReceiverURLString
        )
        XCTAssertEqual(try settingsStore.loadBearerToken(), "")
    }

    @MainActor
    func testDurableCancellationMarkerCannotClearLaterConnection() async throws {
        let stateStore = ReceiverPairingStateStore(
            pendingStore: MemoryReceiverTokenStore(),
            installationIDStore: MemoryReceiverTokenStore(),
            cancellationStore: MemoryReceiverTokenStore(),
            installationIDGenerator: { syntheticInstallationID },
            deviceCredentialGenerator: { syntheticDeviceCredential }
        )
        let suiteName = "PairingBoundCancelTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let activeStore = ToggleFailingReceiverTokenStore()
        let settingsStore = ReceiverSettingsStore(userDefaults: defaults, tokenStore: activeStore)
        try settingsStore.save(
            receiverURLString: "https://old.example/v1/batches",
            bearerToken: "old-synthetic-token"
        )
        let coordinator = ReceiverPairingCoordinator(
            client: makeClient(),
            stateStore: stateStore,
            settingsStore: settingsStore
        )
        activeStore.shouldFail = true
        XCTAssertThrowsError(try coordinator.cancelPendingPairing())
        XCTAssertTrue(try stateStore.hasPendingCancellation())

        activeStore.shouldFail = false
        try settingsStore.save(
            receiverURLString: "https://new.example/v1/batches",
            bearerToken: "new-synthetic-token"
        )
        let recovered = try await coordinator.resumePendingPairing()

        XCTAssertNil(recovered)
        XCTAssertFalse(try stateStore.hasPendingCancellation())
        XCTAssertEqual(settingsStore.receiverURLString, "https://new.example/v1/batches")
        XCTAssertEqual(try settingsStore.loadBearerToken(), "new-synthetic-token")
    }

    @MainActor
    func testLegacyCancellationMarkerRequiresExplicitRetryWithoutClearingCurrentConnection() async throws {
        let cancellationStore = MemoryReceiverTokenStore()
        let stateStore = ReceiverPairingStateStore(
            pendingStore: MemoryReceiverTokenStore(),
            installationIDStore: MemoryReceiverTokenStore(),
            cancellationStore: cancellationStore
        )
        let suiteName = "PairingLegacyCancelTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settingsStore = ReceiverSettingsStore(
            userDefaults: defaults,
            tokenStore: MemoryReceiverTokenStore()
        )
        try settingsStore.save(
            receiverURLString: "https://current.example/v1/batches",
            bearerToken: "current-synthetic-token"
        )
        let coordinator = ReceiverPairingCoordinator(
            client: makeClient(),
            stateStore: stateStore,
            settingsStore: settingsStore
        )
        try cancellationStore.saveToken("cancel-requested")

        do {
            _ = try await coordinator.resumePendingPairing()
            XCTFail("Expected an unbound legacy cancellation marker to remain fail-closed")
        } catch let error as ReceiverPairingStateError {
            XCTAssertEqual(error, .legacyCancellationRequiresRetry)
        }

        XCTAssertTrue(try stateStore.hasPendingCancellation())
        XCTAssertEqual(settingsStore.receiverURLString, "https://current.example/v1/batches")
        XCTAssertEqual(try settingsStore.loadBearerToken(), "current-synthetic-token")

        try coordinator.cancelPendingPairing(
            expectedGeneration: settingsStore.receiverSettingsGenerationToken
        )
        XCTAssertFalse(try stateStore.hasPendingCancellation())
        XCTAssertEqual(try settingsStore.loadBearerToken(), "")
    }

    @MainActor
    func testStaleCancellationDoesNotPoisonNewerConnection() async throws {
        let cancellationStore = MemoryReceiverTokenStore()
        let stateStore = ReceiverPairingStateStore(
            pendingStore: MemoryReceiverTokenStore(),
            installationIDStore: MemoryReceiverTokenStore(),
            cancellationStore: cancellationStore,
            installationIDGenerator: { syntheticInstallationID },
            deviceCredentialGenerator: { syntheticDeviceCredential }
        )
        let suiteName = "PairingStaleCancelTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settingsStore = ReceiverSettingsStore(
            userDefaults: defaults,
            tokenStore: MemoryReceiverTokenStore()
        )
        try settingsStore.save(
            receiverURLString: "https://old.example/v1/batches",
            bearerToken: "old-synthetic-token"
        )
        let staleGeneration = settingsStore.receiverSettingsGenerationToken
        try settingsStore.save(
            receiverURLString: "https://new.example/v1/batches",
            bearerToken: "new-synthetic-token"
        )
        let coordinator = ReceiverPairingCoordinator(
            client: makeClient(),
            stateStore: stateStore,
            settingsStore: settingsStore
        )

        XCTAssertThrowsError(
            try coordinator.cancelPendingPairing(expectedGeneration: staleGeneration)
        ) { error in
            XCTAssertEqual(error as? ReceiverSettingsGenerationError, .staleGeneration)
        }
        XCTAssertFalse(try stateStore.hasPendingCancellation())

        let recovered = try await coordinator.resumePendingPairing()
        XCTAssertNil(recovered)
        XCTAssertEqual(settingsStore.receiverURLString, "https://new.example/v1/batches")
        XCTAssertEqual(try settingsStore.loadBearerToken(), "new-synthetic-token")
    }

    @MainActor
    func testPairingCoordinatorPreservesPendingAndActiveConnectionWhenPromotionFails() async throws {
        let pendingStore = MemoryReceiverTokenStore()
        let stateStore = ReceiverPairingStateStore(
            pendingStore: pendingStore,
            installationIDStore: MemoryReceiverTokenStore(),
            cancellationStore: MemoryReceiverTokenStore(),
            installationIDGenerator: { syntheticInstallationID },
            deviceCredentialGenerator: { syntheticDeviceCredential }
        )
        let suiteName = "PairingPromotionTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let activeStore = ToggleFailingReceiverTokenStore()
        let settingsStore = ReceiverSettingsStore(userDefaults: defaults, tokenStore: activeStore)
        try settingsStore.save(
            receiverURLString: "https://old.example/v1/batches",
            bearerToken: "old-synthetic-token"
        )
        activeStore.shouldFail = true
        let queue = try pairingQueue()
        _ = try stateStore.loadOrCreateInstallationID()
        let coordinator = ReceiverPairingCoordinator(
            client: makeClient(),
            stateStore: stateStore,
            settingsStore: settingsStore, observationOutbox: { queue }
        )
        let invitation = try ReceiverPairingInvitation(jsonData: Data(validInvitationJSON.utf8))
        MockURLProtocol.requestHandler = { request in pairingCompletionResponse(for: request) }

        do {
            _ = try await coordinator.pair(invitation: invitation)
            XCTFail("Expected active Keychain promotion failure")
        } catch {}

        XCTAssertNotNil(try stateStore.loadPending())
        XCTAssertEqual(settingsStore.receiverURLString, "https://old.example/v1/batches")
        activeStore.shouldFail = false
        XCTAssertEqual(try settingsStore.loadBearerToken(), "old-synthetic-token")
        XCTAssertEqual(settingsStore.receiverSettingsGeneration, 1)

        _ = try await coordinator.resumePendingPairing()
        XCTAssertNil(try stateStore.loadPending())
        XCTAssertEqual(try settingsStore.loadBearerToken(), syntheticDeviceCredential)
        XCTAssertEqual(settingsStore.receiverSettingsGeneration, 2)
    }

    @MainActor
    func testKeychainEnrollmentCannotBeReusedAfterContainerLoss() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = MemoryReceiverTokenStore()
        let enrollment = MemoryReceiverTokenStore()
        var paired = false
        func reopen() -> ReceiverPairingStateStore {
            ReceiverPairingStateStore(
                pendingStore: MemoryReceiverTokenStore(), installationIDStore: installation,
                cancellationStore: MemoryReceiverTokenStore(), enrollmentStore: enrollment, canCreateInstallation: { !paired },
                installationIDGenerator: { syntheticInstallationID }
            )
        }
        let first = reopen()
        XCTAssertEqual(try first.loadOrCreateInstallationID(), syntheticInstallationID)
        paired = true
        let outbox = try FileOutbox(directory: root.appendingPathComponent("queue"))
        try reopen().prepareObservationOrder(in: outbox, binding: "binding")
        _ = try outbox.reserveDailyProjectionObservation()
        try FileManager.default.removeItem(at: root)
        let clean = try FileOutbox(directory: outbox.directoryURL)
        XCTAssertThrowsError(try reopen().prepareObservationOrder(in: clean, binding: "binding"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: clean.observationURL.path))
        try installation.saveToken("")
        XCTAssertThrowsError(try reopen().loadOrCreateInstallationID())
    }

    @MainActor
    func testSameURLCannotProveReceiverContinuityEvenAfterOutboxRecovery() async throws {
        let suite = "DirectRenewal.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = ReceiverSettingsStore(userDefaults: defaults, tokenStore: MemoryReceiverTokenStore(),
                                             preCutoverBackupStore: MemoryReceiverTokenStore())
        let invitation = try ReceiverPairingInvitation(jsonData: Data(validInvitationJSON.utf8))
        let state = ReceiverPairingStateStore(
            pendingStore: MemoryReceiverTokenStore(), installationIDStore: MemoryReceiverTokenStore(),
            cancellationStore: MemoryReceiverTokenStore()
        )
        let installation = try state.loadOrCreateInstallationID()
        try settings.save(receiverURLString: invitation.receiverURLString, bearerToken: syntheticDeviceCredential)
        let queue = try pairingQueue()
        let binding = try XCTUnwrap(settings.receiverBindingID)
        let owner = try FileOutbox.ObservationOwner(installationID: installation, receiverBindingID: binding)
        try state.prepareObservationOrder(in: queue, binding: binding)
        let first = try queue.reserveDailyProjectionObservation(for: owner)
        let original = try settings.currentConnectionRecordV2()
        @MainActor final class CurrentOutbox { var value: FileOutbox? }
        let current = CurrentOutbox()
        let coordinator = ReceiverPairingCoordinator(client: makeClient(), stateStore: state,
            settingsStore: settings, observationOutbox: { current.value })
        MockURLProtocol.requestHandler = { _ in
            XCTFail("Neither capability probes nor redemption may run for an ambiguous rotation.")
            throw URLError(.unsupportedURL)
        }
        for expected in [ReceiverPairingStateError.outboxUnavailable, .orderedSource] {
            do {
                _ = try await coordinator.pair(invitation: invitation)
                XCTFail("Renewal must be held")
            } catch { XCTAssertEqual(error as? ReceiverPairingStateError, expected) }
            XCTAssertNil(try state.loadPending())
            XCTAssertEqual(try settings.currentConnectionRecordV2(), original)
            current.value = try FileOutbox(directory: queue.directoryURL)
        }
        let next = try queue.reserveDailyProjectionObservation(for: owner)
        XCTAssertEqual(first.namespace, next.namespace)
        XCTAssertGreaterThan(next.sequence, first.sequence)
    }

    @MainActor
    func testUnpairedUpgradePersistsNewEnrollmentAndFinishesPromotedCleanup() async throws {
        let suite = "Upgrade.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = ReceiverSettingsStore(userDefaults: defaults, tokenStore: MemoryReceiverTokenStore(),
                                             preCutoverBackupStore: MemoryReceiverTokenStore())
        let installation = MemoryReceiverTokenStore()
        try installation.saveToken(syntheticInstallationID)
        let pending = ToggleFailingReceiverTokenStore()
        let enrollment = MemoryReceiverTokenStore()
        let queue = try pairingQueue()
        func state() -> ReceiverPairingStateStore {
            ReceiverPairingStateStore(pendingStore: pending, installationIDStore: installation,
                cancellationStore: MemoryReceiverTokenStore(), enrollmentStore: enrollment,
                canCreateInstallation: settings.receiverSettingsAreCleared)
        }
        func open() -> ReceiverPairingCoordinator {
            ReceiverPairingCoordinator(client: makeClient(), stateStore: state(), settingsStore: settings,
                                       observationOutbox: { queue })
        }
        let invitation = try ReceiverPairingInvitation(jsonData: Data(validInvitationJSON.utf8))
        var requests: [[String: String]] = []
        MockURLProtocol.requestHandler = { request in
            let body = try XCTUnwrap(request.httpBodyStream?.readAllData())
            let fields = try JSONDecoder().decode([String: String].self, from: body)
            requests.append(fields)
            XCTAssertEqual(try state().loadPending()?.redemptionBinding, "")
            XCTAssertEqual(fields["installation_id"], enrollment.token)
            XCTAssertNotEqual(fields["installation_id"], syntheticInstallationID)
            if requests.count == 1 { throw URLError(.timedOut) }
            pending.shouldFail = true
            return pairingCompletionResponse(for: request)
        }
        do {
            _ = try await open().pair(invitation: invitation)
            XCTFail("Expected lost response")
        } catch let error as URLError { XCTAssertEqual(error.code, .timedOut) }
        let staged = try XCTUnwrap(state().loadPending())
        do {
            _ = try await open().resumePendingPairing()
            XCTFail("Expected failed cleanup after promotion")
        } catch SyntheticPairingStoreError.saveFailed {}
        pending.shouldFail = false
        let committed = try XCTUnwrap(settings.currentConnectionRecordV2())
        XCTAssertEqual(try settings.loadBearerToken(), staged.deviceCredential)
        XCTAssertEqual(try state().loadPending(), staged)
        _ = try await open().resumePendingPairing()
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests.first, requests.last)
        XCTAssertNil(try state().loadPending())
        XCTAssertEqual(try settings.currentConnectionRecordV2(), committed)
        try state().prepareObservationOrder(in: queue, binding: settings.receiverBindingID)
        XCTAssertTrue(enrollment.token.isEmpty)
        XCTAssertNoThrow(try queue.reserveDailyProjectionObservation())
    }

    @MainActor
    func testURLMailboxPromotionSurvivesInterruptedPendingCleanup() async throws {
        final class Pending: ReceiverTokenStoring {
            var value = ""
            var failCleanup = true
            func loadToken() -> String { value }
            func saveToken(_ token: String) throws {
                if token.isEmpty, failCleanup {
                    failCleanup = false
                    throw SyntheticPairingStoreError.saveFailed
                }
                value = token
            }
        }
        let suite = "MailboxCleanup.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let primary = MemoryReceiverTokenStore()
        let backup = MemoryReceiverTokenStore()
        let pending = Pending()
        let installation = MemoryReceiverTokenStore()
        let enrollment = MemoryReceiverTokenStore()
        let queue = try pairingQueue()
        let keys = MailboxKeyStore(service: repairService(), keychain: RepairSyntheticMailboxKeychain())
        func settings() -> ReceiverSettingsStore {
            ReceiverSettingsStore(userDefaults: defaults, tokenStore: primary, preCutoverBackupStore: backup)
        }
        func state() -> ReceiverPairingStateStore {
            ReceiverPairingStateStore(pendingStore: pending, installationIDStore: installation,
                cancellationStore: MemoryReceiverTokenStore(), enrollmentStore: enrollment)
        }
        func reopen() -> ReceiverPairingCoordinator {
            ReceiverPairingCoordinator(client: makeClient(), stateStore: state(), settingsStore: settings(),
                observationOutbox: { queue }, mailboxKeyStore: keys)
        }
        let invitation = try ReceiverPairingInvitation(jsonData: Data(mailboxInvitationJSON.utf8))
        var posts = 0
        MockURLProtocol.requestHandler = { request in
            posts += 1
            let completion = pairingCompletionResponse(for: request)
            var body = try XCTUnwrap(JSONSerialization.jsonObject(with: completion.body) as? [String: Any])
            body["mailbox_protocol_version"] = 1
            body["mailbox_receiver_id"] = String(repeating: "1", count: 32)
            body["mailbox_device_id"] = String(repeating: "2", count: 32)
            body["mailbox_receiver_binding_id"] = Data(repeating: 0x43, count: 32).base64URLEncodedString()
            body["mailbox_connection_generation"] = 1
            body["mailbox_receiver_signing_public_key"] = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8"
            body["mailbox_receiver_agreement_public_key"] = "ICEiIyQlJicoKSorLC0uLzAxMjM0NTY3ODk6Ozw9Pj8"
            body["mailbox_receiver_signing_key_id"] = "6c9a98e60055e4d14e5d591d6b7c1104"
            body["mailbox_receiver_agreement_key_id"] = "cf09eac7ec4fb8e8acc48b7cc1ee77e5"
            return MockURLProtocolResponse(response: completion.response, body: try JSONSerialization.data(withJSONObject: body))
        }
        do {
            _ = try await reopen().pair(invitation: invitation)
            XCTFail("Expected interruption after settings promotion")
        } catch SyntheticPairingStoreError.saveFailed {}
        let committed = try XCTUnwrap(settings().currentConnectionRecordV2())
        let staged = try XCTUnwrap(state().loadPending())
        XCTAssertEqual(committed.activation, .paired(activeTransport: .mailbox))
        XCTAssertEqual(staged.installationID, installation.token)
        XCTAssertEqual(try settings().loadBearerToken(), staged.deviceCredential)
        let original = pending.value
        var document = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(original.utf8)) as? [String: Any])
        var identity = try XCTUnwrap(document["redeemedMailboxIdentity"] as? [String: Any])
        identity["receiverID"] = String(repeating: "9", count: 32)
        document["redeemedMailboxIdentity"] = identity
        pending.value = String(decoding: try JSONSerialization.data(withJSONObject: document), as: UTF8.self)
        XCTAssertThrowsError(try reopen().pendingCredentialIsPromoted()) { error in
            XCTAssertEqual(error as? ReceiverPairingStateError, .pendingPairingConflict)
        }
        pending.value = original
        installation.token = UUID().uuidString.lowercased()
        XCTAssertFalse(try reopen().pendingCredentialIsPromoted())
        installation.token = staged.installationID
        XCTAssertEqual(try settings().currentConnectionRecordV2(), committed)
        let resumed = reopen()
        XCTAssertTrue(try resumed.pendingCredentialIsPromoted())
        let recovered = try await resumed.resumePendingPairing()
        XCTAssertEqual(recovered?.bearerToken, staged.deviceCredential)
        XCTAssertEqual(try XCTUnwrap(recovered?.mailboxIdentity).opaqueBinding, committed.localScope.bindingID)
        XCTAssertEqual(try settings().currentConnectionRecordV2(), committed)
        XCTAssertNil(try state().loadPending())
        XCTAssertEqual(posts, 1)
    }

    private func pairingQueue() throws -> FileOutbox {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return try FileOutbox(directory: root.appendingPathComponent("queue"))
    }

    private func makeClient() -> ReceiverClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        return ReceiverClient(session: URLSession(configuration: configuration))
    }
}

#if canImport(ObjectiveC)
private final class ReceiverSessionReleaseObserver {
    private let onRelease: () -> Void

    init(_ onRelease: @escaping () -> Void) {
        self.onRelease = onRelease
    }

    deinit { onRelease() }
}
#endif

private let validInvitationJSON = """
{
  "schema_id": "health_bridge.receiver_pairing_invitation.v2",
  "schema_version": "2.0.0",
  "label": "maintainer-iphone",
  "receiver_url": "https://health-bridge.example.test/v1/batches",
  "redeem_url": "https://health-bridge.example.test/v1/pairing/redeem",
  "invitation_secret": "hbi_synthetic_secret",
  "expires_at": "2026-07-12T09:00:00Z",
  "transport": "direct"
}
"""

private let mailboxInvitationJSON = """
{
  "schema_id": "health_bridge.receiver_pairing_invitation.v2",
  "schema_version": "2.0.0",
  "label": "maintainer-iphone",
  "receiver_url": "https://health-bridge.example.test/v1/batches",
  "redeem_url": "https://health-bridge.example.test/v1/pairing/redeem",
  "invitation_secret": "hbi_synthetic_secret",
  "expires_at": "2026-07-12T09:00:00Z",
  "transport": "mailbox",
  "mailbox_protocol_version": 1
}
"""

private let syntheticInstallationID = "00000000-0000-4000-8000-000000000001"
private let syntheticDeviceCredential = "hb_" + String(repeating: "a", count: 64)
private let secondSyntheticDeviceCredential = "hb_" + String(repeating: "b", count: 64)

private func syntheticPendingPairing(invitation: ReceiverPairingInvitation) -> ReceiverPendingPairing {
    ReceiverPendingPairing(
        label: invitation.label,
        receiverURLString: invitation.receiverURLString,
        redeemURLString: invitation.redeemURLString,
        invitationSecret: invitation.invitationSecret,
        invitationCode: nil,
        installationID: syntheticInstallationID,
        deviceCredential: syntheticDeviceCredential,
        platform: "ios",
        transport: invitation.transport
    )
}

private func syntheticPendingPairing(manualPairing: ReceiverManualPairing) -> ReceiverPendingPairing {
    ReceiverPendingPairing(
        label: "iOS companion",
        receiverURLString: manualPairing.receiverURL.absoluteString,
        redeemURLString: manualPairing.redeemURL.absoluteString,
        invitationSecret: nil,
        invitationCode: manualPairing.invitationCode,
        installationID: syntheticInstallationID,
        deviceCredential: syntheticDeviceCredential,
        platform: "ios"
    )
}

private func pairingCompletionResponse(
    for request: URLRequest,
    receiverURL: String = "https://health-bridge.example.test/v1/batches"
) -> MockURLProtocolResponse {
    let body = """
    {
      "schema_id": "health_bridge.receiver_pairing_completion.v1",
      "schema_version": "1.0.0",
      "label": "maintainer-iphone",
      "receiver_url": "\(receiverURL)"
    }
    """
    return MockURLProtocolResponse(
        response: HTTPURLResponse(
            url: request.url!,
            statusCode: 200,
            httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        )!,
        body: Data(body.utf8)
    )
}

private final class RedirectReceiver: @unchecked Sendable {
    private let status: Int
    private let lock = NSLock()
    private var paths: [String] = []

    init(status: Int) { self.status = status }

    func takePaths() -> [String] {
        lock.withLock {
            defer { paths.removeAll() }
            return paths
        }
    }

    func reply(to connection: NWConnection, partial: Data = Data()) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [self] data, _, end, error in
            let bytes = partial + (data ?? Data())
            if let separator = bytes.range(of: Data("\r\n\r\n".utf8)) {
                let lines = String(decoding: bytes[..<separator.lowerBound], as: UTF8.self)
                    .components(separatedBy: "\r\n")
                let length = lines.first { $0.lowercased().hasPrefix("content-length:") }
                    .flatMap { Int($0.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) } ?? 0
                if bytes.endIndex - separator.upperBound >= length {
                    guard let target = lines.first?.split(separator: " ").dropFirst().first else {
                        connection.cancel()
                        return XCTFail("Missing synthetic request target")
                    }
                    let path = String(target)
                    lock.withLock { paths.append(path) }
                    let result = path == "/health" ? "200 OK" : "\(status) Redirect\r\nLocation: /health"
                    let response = "HTTP/1.1 \(result)\r\nCache-Control: no-store\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                    connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in
                        connection.cancel()
                    })
                    return
                }
            }
            guard !end, error == nil, bytes.count < 16_384 else {
                connection.cancel()
                return XCTFail("Incomplete synthetic HTTP request")
            }
            reply(to: connection, partial: bytes)
        }
    }
}

private struct MockURLProtocolResponse {
    let response: HTTPURLResponse
    let body: Data
    var holdUntilCancelled: XCTestExpectation? = nil
}

private final class MockURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var requestHandler: ((URLRequest) throws -> MockURLProtocolResponse)?
    private var held: XCTestExpectation?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        do {
            let handled = try XCTUnwrap(Self.requestHandler)(request)
            held = handled.holdUntilCancelled
            client?.urlProtocol(self, didReceive: handled.response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: handled.body)
            if held == nil { client?.urlProtocolDidFinishLoading(self) }
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() { held?.fulfill() }
}

private enum SyntheticPairingStoreError: Error {
    case saveFailed
}

private final class MemoryReceiverTokenStore: ReceiverTokenStoring {
    var token = ""
    var beforeSave: ((String) throws -> Void)?

    func loadToken() throws -> String { token }
    func saveToken(_ token: String) throws {
        try beforeSave?(token)
        self.token = token
    }
}

private final class ToggleFailingReceiverTokenStore: ReceiverTokenStoring {
    var shouldFail = false
    private var token = ""

    func loadToken() throws -> String { token }

    func saveToken(_ token: String) throws {
        if shouldFail { throw SyntheticPairingStoreError.saveFailed }
        self.token = token
    }
}

private extension InputStream {
    func readAllData() -> Data {
        open()
        defer { close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while hasBytesAvailable {
            let count = read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }
}
