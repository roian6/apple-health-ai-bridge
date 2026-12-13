import Foundation
import XCTest
#if canImport(HealthBridgeCompanion)
@testable import HealthBridgeCompanion
#else
@testable import HealthBridgeCompanionCore
#endif

final class ReceiverCapabilitiesTests: XCTestCase {
    func testHTTPKnownFieldsAndCompatibleAdditions() throws {
        for supported in [true, false] {
            let data = Data("""
            {"schema_id":"health_bridge.receiver_capabilities.v1","batch_schema_id":"health_bridge.batch.v1",
            "nutrition_supported":\(supported),"future_synthetic":{"enabled":true}}
            """.utf8)
            let value = try XCTUnwrap(ReceiverCapabilities.decodeHTTP(data))
            XCTAssertEqual(value.nutritionSupported, supported)
            XCTAssertEqual(NutritionSupport.decode(data), supported ? .supported : .unsupported)
        }
    }

    func testHTTPDeclarationRequiresUTF8EvenWhenDecoderCanDetectOtherEncodings() throws {
        let json = """
        {"schema_id":"health_bridge.receiver_capabilities.v1","batch_schema_id":"health_bridge.batch.v1",
        "nutrition_supported":false,"extra":"café"}
        """
        XCTAssertEqual(NutritionSupport.decode(Data(json.utf8)), .unsupported)
        let encodings: [(String.Encoding, [UInt8])] = [
            (.utf16LittleEndian, [0xFF, 0xFE]), (.utf16BigEndian, [0xFE, 0xFF]),
            (.utf32LittleEndian, [0xFF, 0xFE, 0, 0]), (.utf32BigEndian, [0, 0, 0xFE, 0xFF]),
        ]
        let ascii = json.replacingOccurrences(of: "café", with: "plain")
        for (encoding, bom) in encodings {
            let bytes = try XCTUnwrap(ascii.data(using: encoding))
            XCTAssertFalse(bytes.starts(with: bom))
            XCTAssertNotNil(String(data: bytes, encoding: .utf8))
            for body in [bytes, Data(bom) + bytes] {
                XCTAssertNil(ReceiverCapabilities.decodeHTTP(body), "\(encoding)")
                XCTAssertEqual(NutritionSupport.decode(body), .unknown)
            }
        }
        let invalid = try XCTUnwrap(json.data(using: .isoLatin1))
        XCTAssertNil(ReceiverCapabilities.decodeHTTP(invalid))
    }

    func testHTTPInvalidRequiredFieldsRemainUnknown() {
        for value in ["null", "1", "\"true\""] {
            let data = Data("""
            {"schema_id":"health_bridge.receiver_capabilities.v1","batch_schema_id":"health_bridge.batch.v1","nutrition_supported":\(value)}
            """.utf8)
            XCTAssertNil(ReceiverCapabilities.decodeHTTP(data))
            XCTAssertEqual(NutritionSupport.decode(data), .unknown)
        }
        for data in [Data("{}".utf8), Data("[]".utf8), Data("{\"nutrition_supported\":true}".utf8)] {
            XCTAssertNil(ReceiverCapabilities.decodeHTTP(data))
        }
    }
}
