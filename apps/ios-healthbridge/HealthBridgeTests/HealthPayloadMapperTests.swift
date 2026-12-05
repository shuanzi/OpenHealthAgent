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

        let payload = try XCTUnwrap(HealthPayloadMapper().mapQuantity(record))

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

            let payload = try XCTUnwrap(HealthPayloadMapper().mapQuantity(record))

            XCTAssertEqual(payload.metricType, definition.metricType)
            XCTAssertEqual(payload.unit, definition.serverUnit)
        }
    }

    func testMapsEnhancedSamplesToContractMetricsAndUnits() throws {
        var cases: [(HKQuantityTypeIdentifier, HKUnit, Double, String, String, Double)] = [
            (.respiratoryRate, HKUnit.count().unitDivided(by: .minute()), 15, "respiratory_rate_bpm", "count/min", 15),
            (.appleSleepingWristTemperature, .degreeCelsius(), 36.25, "wrist_temperature_delta_c", "degC", 36.25),
            (.oxygenSaturation, .percent(), 0.98, "oxygen_saturation_pct", "%", 98),
            (.appleWalkingSteadiness, .percent(), 0.82, "walking_steadiness_pct", "%", 82),
            (.walkingSpeed, HKUnit.meter().unitDivided(by: .second()), 1.5, "walking_speed_mps", "m/s", 1.5),
            (.dietaryCaffeine, .gram(), 0.08, "dietary_caffeine_mg", "mg", 80),
            (.dietaryWater, .liter(), 0.35, "dietary_water_ml", "mL", 350),
        ]
        if #available(iOS 18.0, *) {
            cases.append((.workoutEffortScore, .appleEffortScore(), 7, "workout_effort_score", "score", 7))
        }
        let date = Date(timeIntervalSince1970: 0)
        let adapter = HealthStoreAdapter()
        for (identifier, unit, rawValue, metricType, serverUnit, expectedValue) in cases {
            let type = try XCTUnwrap(HKObjectType.quantityType(forIdentifier: identifier))
            let sample = HKQuantitySample(type: type, quantity: .init(unit: unit, doubleValue: rawValue),
                                          start: date, end: date)
            guard case let .quantity(record) = try adapter.record(for: sample) else {
                return XCTFail("Expected enhanced metric for \(identifier)")
            }
            let payload = try XCTUnwrap(HealthPayloadMapper().mapQuantity(record))
            XCTAssertEqual(payload.externalUUID, sample.uuid.uuidString)
            XCTAssertEqual(payload.originalType, identifier.rawValue)
            XCTAssertEqual(payload.metricType, metricType)
            XCTAssertEqual(payload.unit, serverUnit)
            XCTAssertEqual(try XCTUnwrap(payload.value), expectedValue, accuracy: 0.000_001)
        }
    }

    func testWristTemperatureMapsOnlyFiniteAbsoluteCelsiusUpsertsInRange() throws {
        let date = iso("2026-06-22T08:00:00+08:00")
        let mapper = HealthPayloadMapper()
        func wristRecord(_ value: Double?, operation: IngestOperation = .upsert) -> QuantityRecord {
            QuantityRecord(
                uuid: uuid(12),
                originalType: HKQuantityTypeIdentifier.appleSleepingWristTemperature.rawValue,
                value: value,
                unit: "degC",
                start: date,
                end: date,
                sourceName: nil,
                sourceDevice: nil,
                operation: operation
            )
        }

        for value in [25.0, 36.25, 45.0] {
            let payload = try XCTUnwrap(mapper.mapQuantity(wristRecord(value)))
            XCTAssertEqual(payload.metricType, "wrist_temperature_delta_c")
            XCTAssertEqual(payload.value, value)
            XCTAssertEqual(payload.unit, "degC")
        }

        for value in [0.2, -1.5, 50.0, .nan, .infinity, -.infinity] {
            XCTAssertNil(try mapper.mapQuantity(wristRecord(value)), "Unexpected wrist sample for \(value)")
        }
        XCTAssertNil(try mapper.mapQuantity(wristRecord(nil)))

        let deletion = try XCTUnwrap(mapper.mapQuantity(wristRecord(nil, operation: .delete)))
        XCTAssertEqual(deletion.operation, .delete)
    }

    func testMindfulSessionMapsItsIntervalToFractionalMinutes() throws {
        let start = Date(timeIntervalSince1970: 0)
        let type = try XCTUnwrap(HKObjectType.categoryType(forIdentifier: .mindfulSession))
        let sample = HKCategorySample(type: type, value: HKCategoryValue.notApplicable.rawValue,
                                      start: start, end: start.addingTimeInterval(150))
        guard case let .quantity(record) = try HealthStoreAdapter().record(for: sample) else {
            return XCTFail("Expected mindful duration")
        }

        let payload = try XCTUnwrap(HealthPayloadMapper().mapQuantity(record))

        XCTAssertEqual(payload.externalUUID, sample.uuid.uuidString)
        XCTAssertEqual(payload.originalType, HKCategoryTypeIdentifier.mindfulSession.rawValue)
        XCTAssertEqual(payload.metricType, "mindful_minutes")
        XCTAssertEqual(payload.unit, "min")
        XCTAssertEqual(payload.value, 2.5)
    }

    func testRejectsQuantityOutsideReadAllowlist() {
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

        let payload = try XCTUnwrap(HealthPayloadMapper().mapQuantity(record))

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
            maxHeartRate: 165,
            sourceName: "Strava",
            sourceDevice: "Apple Watch",
            sourceBundleID: "com.strava.stravaride"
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
        XCTAssertEqual(payload.sourceName, "Strava")
        XCTAssertEqual(payload.sourceDevice, "Apple Watch")
        XCTAssertEqual(payload.sourceBundleID, "com.strava.stravaride")
    }

    func testWorkoutSourceEncodingUsesExactContractKeysAndRoundTrips() throws {
        let payload = WorkoutPayload(
            externalUUID: uuid(13).uuidString, workoutType: "running", operation: .upsert,
            startTime: iso("2026-06-22T08:00:00+08:00"), endTime: iso("2026-06-22T08:30:00+08:00"),
            durationSec: 1_800, totalEnergyKcal: 220.5, distanceM: 5_000,
            averageHeartRate: 140, maxHeartRate: 165,
            sourceName: "Strava", sourceDevice: "Apple Watch", sourceBundleID: "com.strava.stravaride"
        )
        let data = try JSONEncoder().encode(payload)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])

        XCTAssertEqual(Set(object.keys), [
            "external_uuid", "workout_type", "operation", "start_time", "end_time", "duration_sec",
            "total_energy_kcal", "distance_m", "avg_heart_rate", "max_heart_rate",
            "source_name", "source_device", "source_bundle_id",
        ])
        XCTAssertEqual(object["source_name"] as? String, "Strava")
        XCTAssertEqual(object["source_device"] as? String, "Apple Watch")
        XCTAssertEqual(object["source_bundle_id"] as? String, "com.strava.stravaride")
        XCTAssertEqual(try JSONDecoder().decode(WorkoutPayload.self, from: data), payload)
    }

    func testLegacyWorkoutPayloadDecodesMissingSourcesAndOmitsNilKeys() throws {
        let data = Data("""
            {"external_uuid":"00000000-0000-0000-0000-000000000014","workout_type":"walking",
             "operation":"upsert","start_time":"2026-06-22T08:00:00+08:00",
             "end_time":"2026-06-22T08:30:00+08:00","duration_sec":1800}
            """.utf8)
        let payload = try JSONDecoder().decode(WorkoutPayload.self, from: data)

        XCTAssertNil(payload.sourceName)
        XCTAssertNil(payload.sourceDevice)
        XCTAssertNil(payload.sourceBundleID)
        XCTAssertEqual(payload.durationSec, 1_800)
        XCTAssertEqual(payload.startTime.rawValue, "2026-06-22T08:00:00+08:00")
        let encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(payload)) as? [String: Any])
        XCTAssertNil(encoded["source_name"])
        XCTAssertNil(encoded["source_device"])
        XCTAssertNil(encoded["source_bundle_id"])
    }

    func testWorkoutMapperPreservesMissingAndBlankSourceValues() {
        for source: String? in [nil, "", " \t "] {
            let record = WorkoutRecord(
                uuid: uuid(15), workoutType: "walking",
                start: iso("2026-06-22T08:00:00+08:00"), end: iso("2026-06-22T08:30:00+08:00"),
                durationSec: nil, totalEnergyKcal: nil, distanceM: nil, averageHeartRate: nil, maxHeartRate: nil,
                sourceName: source, sourceDevice: source, sourceBundleID: source
            )
            let payload = HealthPayloadMapper().mapWorkout(record)
            XCTAssertEqual(payload.sourceName, source)
            XCTAssertEqual(payload.sourceDevice, source)
            XCTAssertEqual(payload.sourceBundleID, source)
        }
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
        let sample = try XCTUnwrap(HealthPayloadMapper().mapQuantity(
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
        ))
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
        let sample = try XCTUnwrap(mapper.mapQuantity(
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
        ))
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
