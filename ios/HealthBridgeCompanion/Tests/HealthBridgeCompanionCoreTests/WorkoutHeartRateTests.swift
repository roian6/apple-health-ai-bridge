import Foundation
#if canImport(HealthKit)
import HealthKit
#endif
import XCTest
@testable import HealthBridgeCompanionCore

final class WorkoutHeartRateTests: XCTestCase {
    private func summary() throws -> HealthKitWorkoutSummary {
        HealthKitWorkoutSummary(
            uuid: try XCTUnwrap(UUID(uuidString: "00000000-0000-4000-8000-000000000001")),
            workoutType: "walking", start: Date(timeIntervalSinceReferenceDate: 0),
            end: Date(timeIntervalSinceReferenceDate: 120), durationSeconds: 90,
            activeEnergyKcal: 0, distanceMeters: nil
        )
    }

    func testMatchesSyntheticRequestWithoutChangingBatch() throws {
        struct Request: Decodable {
            let workout: HealthBridgeWorkout
            let observed_at: String
            let heart_rate_bpm: [String: Double]
        }
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        let path = "tests/fixtures/workout_heart_rate_request.synthetic.json"
        let bytes = try Data(contentsOf: root.appendingPathComponent(path))
        let request = try JSONDecoder().decode(Request.self, from: bytes)
        let row = try summary()
        let observed = row.end.addingTimeInterval(60)
        let snapshot = try XCTUnwrap(WorkoutHeartRate(
            summary: row, observedAt: observed, minimum: 80, average: 100.5, maximum: 120
        ))
        XCTAssertEqual(snapshot.workout, request.workout)
        XCTAssertEqual(snapshot.observedAt, request.observed_at)
        XCTAssertEqual(snapshot.minimum, request.heart_rate_bpm["minimum"])
        XCTAssertEqual(snapshot.average, request.heart_rate_bpm["average"])
        XCTAssertEqual(snapshot.maximum, request.heart_rate_bpm["maximum"])

        let batch = WorkoutSyncBatchFactory.makeWorkoutBatch(
            workouts: [row], windowStart: row.start, windowEnd: row.end, generatedAt: observed
        )
        XCTAssertEqual(batch.workouts, [request.workout])
        let legacy = try HealthBridgeBatchEncoder().encode(batch)
        XCTAssertEqual(batch.schemaVersion, "1.0.0")
        XCTAssertFalse(String(decoding: legacy, as: UTF8.self).contains("heart_rate_bpm"))
        _ = try ReceiverBatchExpectation(payload: legacy)
        try DeliveryProtocolV1.validatePayload(legacy)
        XCTAssertThrowsError(try ReceiverBatchExpectation(payload: bytes))
        XCTAssertThrowsError(try DeliveryProtocolV1.validatePayload(bytes))
    }

    func testIncompleteAndInvalidStatistics() throws {
        let row = try summary()
        let sparse = try XCTUnwrap(WorkoutHeartRate(
            summary: row, observedAt: row.end, minimum: nil, average: 100, maximum: nil
        ))
        XCTAssertNil(sparse.minimum)
        XCTAssertNil(sparse.maximum)
        XCTAssertEqual(sparse.workout.energyKcal, 0)
        XCTAssertNil(sparse.workout.distanceMeters)
        XCTAssertNil(WorkoutHeartRate(
            summary: row, observedAt: row.start, minimum: nil, average: 100, maximum: nil
        ))
        for value: Double? in [nil, 0, -1, .nan, .infinity] {
            XCTAssertNil(WorkoutHeartRate(
                summary: row, observedAt: row.end, minimum: nil, average: value, maximum: nil
            ))
        }
        XCTAssertNil(WorkoutHeartRate(
            summary: row, observedAt: row.end, minimum: 110, average: nil, maximum: 90
        ))
    }

    #if canImport(HealthKit)
    func testUnits() {
        let rate = HKQuantity(unit: HKUnit.count().unitDivided(by: .second()), doubleValue: 2)
        XCTAssertEqual(WorkoutHeartRate.bpm(rate), 120)
        XCTAssertNil(WorkoutHeartRate.bpm(HKQuantity(unit: .meter(), doubleValue: 1)))
        XCTAssertNil(WorkoutHeartRate.bpm(nil))
    }
    #endif
}
