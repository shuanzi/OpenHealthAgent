import HealthKit
import XCTest
@testable import HealthBridge

final class HealthPayloadMapperTests: XCTestCase {
    func testMapsStepRecordToContractPayload() throws {
        let record = QuantityRecord(
            uuid: uuid(1),
            originalType: HKQuantityTypeIdentifier.stepCount.rawValue,
            value: 1_200,
            unit: "count",
            start: iso("2026-06-22T08:00:00+08:00"),
            end: iso("2026-06-22T09:00:00+08:00"),
            sourceName: "iPhone",
            sourceDevice: nil
        )

        let payload = try HealthPayloadMapper().mapQuantity(record)

        XCTAssertEqual(payload.externalUUID, uuid(1).uuidString)
        XCTAssertEqual(payload.metricType, "steps")
        XCTAssertEqual(payload.originalType, HKQuantityTypeIdentifier.stepCount.rawValue)
        XCTAssertEqual(payload.operation, .upsert)
        XCTAssertEqual(payload.value, 1_200)
        XCTAssertEqual(payload.unit, "count")
        XCTAssertEqual(payload.sourceName, "iPhone")
        XCTAssertNil(payload.sourceDevice)
    }

    func testMapsEveryQuantityIdentifierToItsContractUnit() throws {
        for (identifier, definition) in HealthDataCatalog.quantityMetrics {
            let record = QuantityRecord(
                uuid: uuid(2),
                originalType: identifier.rawValue,
                value: 1,
                unit: definition.serverUnit,
                start: iso("2026-06-22T08:00:00+08:00"),
                end: iso("2026-06-22T09:00:00+08:00"),
                sourceName: nil,
                sourceDevice: nil
            )

            let payload = try HealthPayloadMapper().mapQuantity(record)

            XCTAssertEqual(payload.metricType, definition.metricType)
            XCTAssertEqual(payload.unit, definition.serverUnit)
        }
    }

    func testRejectsQuantityOutsideCoreAllowlist() {
        let record = QuantityRecord(
            uuid: uuid(3),
            originalType: "HKQuantityTypeIdentifierBloodGlucose",
            value: 5,
            unit: "mmol/L",
            start: iso("2026-06-22T08:00:00+08:00"),
            end: iso("2026-06-22T09:00:00+08:00"),
            sourceName: nil,
            sourceDevice: nil
        )

        XCTAssertThrowsError(try HealthPayloadMapper().mapQuantity(record))
    }

    func testRejectsBodyMassWhenUnitIsNotCanonicalKilograms() {
        let record = QuantityRecord(
            uuid: uuid(7),
            originalType: HKQuantityTypeIdentifier.bodyMass.rawValue,
            value: 150,
            unit: "lb",
            start: iso("2026-06-22T08:00:00+08:00"),
            end: iso("2026-06-22T09:00:00+08:00"),
            sourceName: nil,
            sourceDevice: nil
        )

        XCTAssertThrowsError(try HealthPayloadMapper().mapQuantity(record)) { error in
            XCTAssertEqual(
                error.localizedDescription,
                "Quantity body_mass_kg requires canonical unit kg, got lb"
            )
        }
    }

    func testMapsBodyMassWhenUnitIsCanonicalKilograms() throws {
        let record = QuantityRecord(
            uuid: uuid(8),
            originalType: HKQuantityTypeIdentifier.bodyMass.rawValue,
            value: 68,
            unit: "kg",
            start: iso("2026-06-22T08:00:00+08:00"),
            end: iso("2026-06-22T09:00:00+08:00"),
            sourceName: nil,
            sourceDevice: nil
        )

        let payload = try HealthPayloadMapper().mapQuantity(record)

        XCTAssertEqual(payload.metricType, "body_mass_kg")
        XCTAssertEqual(payload.value, 68)
        XCTAssertEqual(payload.unit, "kg")
    }

    func testMapsWorkoutRecordToContractPayload() {
        let record = WorkoutRecord(
            uuid: uuid(4),
            workoutType: "running",
            start: iso("2026-06-22T08:00:00+08:00"),
            end: iso("2026-06-22T08:30:00+08:00"),
            durationSec: 1_800,
            totalEnergyKcal: 220.5,
            distanceM: 5_000,
            averageHeartRate: 140,
            maxHeartRate: 165
        )

        let payload = HealthPayloadMapper().mapWorkout(record)

        XCTAssertEqual(payload.externalUUID, uuid(4).uuidString)
        XCTAssertEqual(payload.workoutType, "running")
        XCTAssertEqual(payload.operation, .upsert)
        XCTAssertEqual(payload.durationSec, 1_800)
        XCTAssertEqual(payload.totalEnergyKcal, 220.5)
        XCTAssertEqual(payload.distanceM, 5_000)
        XCTAssertEqual(payload.averageHeartRate, 140)
        XCTAssertEqual(payload.maxHeartRate, 165)
    }

    func testMapsSleepStagesAndUnknownFallback() throws {
        XCTAssertEqual(HealthPayloadMapper.sleepStage(for: HKCategoryValueSleepAnalysis.inBed.rawValue), .inBed)
        XCTAssertEqual(HealthPayloadMapper.sleepStage(for: HKCategoryValueSleepAnalysis.asleepUnspecified.rawValue), .asleep)
        XCTAssertEqual(HealthPayloadMapper.sleepStage(for: HKCategoryValueSleepAnalysis.awake.rawValue), .awake)
        XCTAssertEqual(HealthPayloadMapper.sleepStage(for: HKCategoryValueSleepAnalysis.asleepREM.rawValue), .rem)
        XCTAssertEqual(HealthPayloadMapper.sleepStage(for: HKCategoryValueSleepAnalysis.asleepCore.rawValue), .core)
        XCTAssertEqual(HealthPayloadMapper.sleepStage(for: HKCategoryValueSleepAnalysis.asleepDeep.rawValue), .deep)
        XCTAssertEqual(HealthPayloadMapper.sleepStage(for: Int.max), .unknown)

        let payload = HealthPayloadMapper().mapSleep(
            SleepRecord(
                uuid: uuid(5),
                value: HKCategoryValueSleepAnalysis.asleepREM.rawValue,
                start: iso("2026-06-22T00:00:00+08:00"),
                end: iso("2026-06-22T01:00:00+08:00"),
                sourceName: "Apple Watch"
            )
        )
        XCTAssertEqual(payload.externalUUID, uuid(5).uuidString)
        XCTAssertEqual(payload.stage, .rem)
        XCTAssertEqual(payload.operation, .upsert)
        XCTAssertEqual(payload.sourceName, "Apple Watch")
    }

    func testEncodesBatchAndPayloadsWithContractCodingKeys() throws {
        let sample = try HealthPayloadMapper().mapQuantity(
            QuantityRecord(
                uuid: uuid(6),
                originalType: HKQuantityTypeIdentifier.stepCount.rawValue,
                value: 10,
                unit: "count",
                start: iso("2026-06-22T08:00:00+08:00"),
                end: iso("2026-06-22T09:00:00+08:00"),
                sourceName: nil,
                sourceDevice: nil
            )
        )
        let sentAt = iso("2026-06-22T10:00:00+08:00")
        let batch = IngestBatch(
            deviceID: "device-1",
            batchID: "batch-1",
            sentAt: sentAt,
            source: .healthkit,
            samples: [sample],
            workouts: [],
            sleepSegments: []
        )

        let encoder = JSONEncoder()
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: encoder.encode(batch)) as? [String: Any]
        )
        let encodedSample = try XCTUnwrap((object["samples"] as? [[String: Any]])?.first)

        XCTAssertEqual(Set(object.keys), [
            "device_id", "batch_id", "sent_at", "source", "samples", "workouts", "sleep_segments",
        ])
        XCTAssertEqual(encodedSample["external_uuid"] as? String, uuid(6).uuidString)
        XCTAssertEqual(encodedSample["metric_type"] as? String, "steps")
        XCTAssertEqual(encodedSample["original_type"] as? String, HKQuantityTypeIdentifier.stepCount.rawValue)
        XCTAssertNotNil(encodedSample["start_time"])
        XCTAssertNotNil(encodedSample["end_time"])
        XCTAssertEqual(batch.batchID, "batch-1")
        XCTAssertEqual(batch.sentAt, sentAt)
        XCTAssertEqual(batch.samples, [sample])
    }

    func testEncodesAllPayloadTimesWithoutDiscardingOriginalOffset() throws {
        let startText = "2026-06-22T00:30:00+08:00"
        let endText = "2026-06-22T01:00:00+08:00"
        let start = iso(startText)
        let end = iso(endText)
        let mapper = HealthPayloadMapper()
        let sample = try mapper.mapQuantity(
            QuantityRecord(
                uuid: uuid(9),
                originalType: HKQuantityTypeIdentifier.stepCount.rawValue,
                value: 10,
                unit: "count",
                start: start,
                end: end,
                sourceName: nil,
                sourceDevice: nil
            )
        )
        let workout = mapper.mapWorkout(
            WorkoutRecord(
                uuid: uuid(10),
                workoutType: "walking",
                start: start,
                end: end,
                durationSec: 1_800,
                totalEnergyKcal: nil,
                distanceM: nil,
                averageHeartRate: nil,
                maxHeartRate: nil
            )
        )
        let sleep = mapper.mapSleep(
            SleepRecord(
                uuid: uuid(11),
                value: HKCategoryValueSleepAnalysis.asleepCore.rawValue,
                start: start,
                end: end,
                sourceName: "Apple Watch"
            )
        )
        let batch = IngestBatch(
            deviceID: "device-1",
            batchID: "batch-offset",
            sentAt: end,
            source: .healthkit,
            samples: [sample],
            workouts: [workout],
            sleepSegments: [sleep]
        )

        let encoder = JSONEncoder()
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: encoder.encode(batch)) as? [String: Any]
        )
        let encodedSample = try XCTUnwrap((object["samples"] as? [[String: Any]])?.first)
        let encodedWorkout = try XCTUnwrap((object["workouts"] as? [[String: Any]])?.first)
        let encodedSleep = try XCTUnwrap((object["sleep_segments"] as? [[String: Any]])?.first)

        XCTAssertEqual(encodedSample["start_time"] as? String, startText)
        XCTAssertEqual(encodedWorkout["start_time"] as? String, startText)
        XCTAssertEqual(encodedSleep["start_time"] as? String, startText)
        XCTAssertEqual(encodedSample["end_time"] as? String, endText)
        XCTAssertEqual(encodedWorkout["end_time"] as? String, endText)
        XCTAssertEqual(encodedSleep["end_time"] as? String, endText)
    }

    func testRejectsBatchSourceOutsideHealthKitContract() throws {
        let data = Data(
            """
            {
              "device_id": "device-1",
              "batch_id": "batch-1",
              "sent_at": "2026-06-22T02:00:00Z",
              "source": "third_party",
              "samples": [],
              "workouts": [],
              "sleep_segments": []
            }
            """.utf8
        )
        XCTAssertThrowsError(try JSONDecoder().decode(IngestBatch.self, from: data))
    }

    private func iso(_ value: String) -> RFC3339Timestamp {
        try! RFC3339Timestamp(value)
    }

    private func uuid(_ suffix: Int) -> UUID {
        UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", suffix))!
    }
}
