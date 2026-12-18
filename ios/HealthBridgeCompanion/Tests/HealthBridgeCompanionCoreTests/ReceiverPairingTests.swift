import XCTest
@testable import HealthBridgeCompanionCore

final class ReceiverPairingTests: XCTestCase {
    func testDecodesReceiverPairingBundleJSON() throws {
        let bundle = try ReceiverPairingBundle(jsonData: Data(validPairingJSON.utf8))

        XCTAssertEqual(bundle.schemaID, "health_bridge.receiver_pairing.v1")
        XCTAssertEqual(bundle.schemaVersion, "1.0.0")
        XCTAssertEqual(bundle.label, "maintainer-iphone")
        XCTAssertEqual(bundle.receiverURLString, "https://health-bridge.example.test/v1/batches")
        XCTAssertEqual(bundle.bearerToken, "hb_pairing_secret")
        XCTAssertEqual(bundle.tokenPrefix, "hb_pairing_")
        XCTAssertEqual(bundle.createdAt, "2026-06-10T09:00:00Z")
        XCTAssertEqual(bundle.receiverURL?.scheme, "https")
    }

    func testDecodesHealthBridgeDeepLinkPayload() throws {
        let deepLink = makeDeepLink(for: validPairingJSON)

        let bundle = try ReceiverPairingBundle(deepLink: deepLink)

        XCTAssertEqual(bundle.receiverURLString, "https://health-bridge.example.test/v1/batches")
        XCTAssertEqual(bundle.bearerToken, "hb_pairing_secret")
    }

    func testRejectsUnsupportedPairingSchema() throws {
        let invalidJSON = validPairingJSON.replacingOccurrences(
            of: "health_bridge.receiver_pairing.v1",
            with: "health_bridge.batch.v1"
        )

        XCTAssertThrowsError(try ReceiverPairingBundle(jsonData: Data(invalidJSON.utf8))) { error in
            XCTAssertEqual(error as? ReceiverPairingBundleError, .unsupportedSchema)
        }
    }

    func testRejectsNonHTTPReceiverURL() throws {
        let invalidJSON = validPairingJSON.replacingOccurrences(
            of: "https://health-bridge.example.test/v1/batches",
            with: "file:///tmp/receiver"
        )

        XCTAssertThrowsError(try ReceiverPairingBundle(jsonData: Data(invalidJSON.utf8))) { error in
            XCTAssertEqual(error as? ReceiverPairingBundleError, .invalidReceiverURL)
        }
    }

    func testDecodesV2InvitationFromCustomDeepLink() throws {
        let deepLink = makeDeepLink(for: validInvitationJSON)

        let material = try ReceiverPairingMaterial(deepLink: deepLink)

        guard case .invitation(let invitation) = material else {
            return XCTFail("Expected invitation material")
        }
        XCTAssertEqual(invitation.schemaID, "health_bridge.receiver_pairing_invitation.v2")
        XCTAssertEqual(invitation.receiverURLString, "https://health-bridge.example.test/v1/batches")
        XCTAssertEqual(invitation.redeemURLString, "https://health-bridge.example.test/v1/pairing/redeem")
        XCTAssertEqual(invitation.invitationSecret, "hbi_synthetic_secret")
        XCTAssertEqual(invitation.expiresAt, "2026-07-12T09:00:00Z")
        XCTAssertEqual(invitation.transport, .direct)
        XCTAssertNil(invitation.mailboxProtocolVersion)
    }

    func testLegacyV2InvitationWithoutTransportRemainsDirect() throws {
        let invitation = try ReceiverPairingInvitation(
            jsonData: Data(legacyDirectInvitationJSON.utf8)
        )

        XCTAssertEqual(invitation.transport, .direct)
        XCTAssertNil(invitation.mailboxProtocolVersion)
    }

    func testMailboxTransportRequiresExplicitTransportAndVersionOne() {
        let capability = ",\n  \"mailbox_protocol_version\": 1"
        let rows = [
            ("explicit mailbox v1", mailboxInvitationJSON, true),
            ("capability without transport", legacyDirectInvitationJSON.replacingOccurrences(
                of: "\n}", with: capability + "\n}"
            ), false),
            ("direct with capability", validInvitationJSON.replacingOccurrences(
                of: "\n}", with: capability + "\n}"
            ), false),
            ("missing version", mailboxInvitationJSON.replacingOccurrences(of: capability, with: ""), false),
            ("unsupported version", mailboxInvitationJSON.replacingOccurrences(
                of: capability, with: ",\n  \"mailbox_protocol_version\": 2"
            ), false),
        ]
        for (label, json, accepted) in rows {
            do {
                let invitation = try ReceiverPairingInvitation(jsonData: Data(json.utf8))
                XCTAssertTrue(accepted, label)
                XCTAssertEqual(invitation.transport, .mailbox, label)
                XCTAssertEqual(invitation.mailboxProtocolVersion, 1, label)
            } catch {
                XCTAssertFalse(accepted, label)
                XCTAssertEqual(error as? ReceiverPairingBundleError, .unsupportedTransport, label)
            }
        }
    }

    func testDecodesV2InvitationFromFutureHTTPSPairLink() throws {
        let deepLink = makeDeepLink(
            for: validInvitationJSON,
            baseURL: "https://pair.example.test/pair"
        )

        let material = try ReceiverPairingMaterial(deepLink: deepLink)

        guard case .invitation(let invitation) = material else {
            return XCTFail("Expected invitation material")
        }
        XCTAssertEqual(invitation.invitationSecret, "hbi_synthetic_secret")
    }

    func testMaterialDecoderKeepsLegacyV1Compatibility() throws {
        let material = try ReceiverPairingMaterial.decode(validPairingJSON)

        guard case .legacy(let bundle) = material else {
            return XCTFail("Expected legacy material")
        }
        XCTAssertEqual(bundle.bearerToken, "hb_pairing_secret")
    }

    func testV2InvitationRejectsCrossOriginRedeemURL() throws {
        let invalidJSON = validInvitationJSON.replacingOccurrences(
            of: "https://health-bridge.example.test/v1/pairing/redeem",
            with: "https://attacker.example/v1/pairing/redeem"
        )

        XCTAssertThrowsError(try ReceiverPairingMaterial.decode(invalidJSON)) { error in
            XCTAssertEqual(error as? ReceiverPairingBundleError, .crossOriginRedeemURL)
        }
    }

    func testManualPairingNormalizesCodeAndDerivesReceiverEndpoints() {
        let root = "https://health-bridge.example.test"
        let encoded = root + ":8443/a%2Fb/c%20d"
        let original = encoded + "/v1/batches?keep=1#fragment"
        let prefix = root + ":8443/api/health-bridge"
        let batches = "/v1/batches"
        let redeem = "/v1/pairing/redeem"
        let code = "abcde-fghjk-mnpqr"
        let rows = [
            ("root", root, " abcde fghjk mnpqr ", root + batches, root + redeem),
            ("escaped prefix", original, code, original, encoded + redeem),
            ("trimmed prefix", " \(prefix)\(batches) ", code, prefix + batches, prefix + redeem),
            ("batch endpoint", root + batches, code, root + batches, root + redeem),
            ("custom upload", root + "/custom/upload", code, root + "/custom/upload", root + redeem),
            ("non-batch path", root + "/api/health-bridge", code, root + "/api/health-bridge", root + redeem),
        ]
        for (label, server, input, receiverURL, redeemURL) in rows {
            do {
                let manual = try ReceiverManualPairing(serverURLString: server, invitationCode: input)
                XCTAssertEqual(manual.invitationCode, "ABCDE-FGHJK-MNPQR", label)
                XCTAssertEqual(manual.receiverURL.absoluteString, receiverURL, label)
                XCTAssertEqual(manual.redeemURL.absoluteString, redeemURL, label)
            } catch {
                XCTFail("\(label) threw \(error)")
            }
        }
    }

    func testIncomingPairingPolicy() {
        let rows: [(String, Bool, Bool, ReceiverIncomingPairingDecision)] = [
            ("nothing pending", false, false, .importIncoming),
            ("matching invitation", true, true, .resumeMatchingPending),
            ("different invitation", true, false, .rejectDifferentPending),
        ]
        for (label, pending, matches, expected) in rows {
            let decision = ReceiverIncomingPairingPolicy.decision(
                hasPendingPairing: pending, matchesPendingInvitation: matches
            )
            XCTAssertEqual(decision, expected, label)
        }
    }
}

private let validPairingJSON = """
{
  "schema_id": "health_bridge.receiver_pairing.v1",
  "schema_version": "1.0.0",
  "label": "maintainer-iphone",
  "receiver_url": "https://health-bridge.example.test/v1/batches",
  "bearer_token": "hb_pairing_secret",
  "token_prefix": "hb_pairing_",
  "created_at": "2026-06-10T09:00:00Z",
  "warning": "This pairing bundle contains a receiver bearer-token secret."
}
"""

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

private let legacyDirectInvitationJSON = """
{
  "schema_id": "health_bridge.receiver_pairing_invitation.v2",
  "schema_version": "2.0.0",
  "label": "maintainer-iphone",
  "receiver_url": "https://health-bridge.example.test/v1/batches",
  "redeem_url": "https://health-bridge.example.test/v1/pairing/redeem",
  "invitation_secret": "hbi_synthetic_secret",
  "expires_at": "2026-07-12T09:00:00Z"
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

private func makeDeepLink(
    for json: String,
    baseURL: String = "healthbridge://pair"
) -> URL {
    let base64 = Data(json.utf8)
        .base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
    return URL(string: "\(baseURL)?payload=\(base64)")!
}
