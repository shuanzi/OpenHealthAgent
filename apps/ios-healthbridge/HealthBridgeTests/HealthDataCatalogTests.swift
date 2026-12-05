import HealthKit
import XCTest
@testable import HealthBridge

final class HealthDataCatalogTests: XCTestCase {
    func testContainsExactlyTheThirteenContractQuantityMetrics() {
        let expected: [HKQuantityTypeIdentifier: String] = [
            .stepCount: "steps",
            .distanceWalkingRunning: "walking_running_distance_m",
            .activeEnergyBurned: "active_energy_kcal",
            .appleExerciseTime: "exercise_minutes",
            .appleStandTime: "stand_hours",
            .heartRate: "heart_rate_bpm",
            .restingHeartRate: "resting_heart_rate_bpm",
            .heartRateVariabilitySDNN: "hrv_ms",
            .vo2Max: "vo2_max_ml_kg_min",
            .walkingHeartRateAverage: "walking_heart_rate_avg_bpm",
            .bodyMass: "body_mass_kg",
            .bodyMassIndex: "bmi",
            .bodyFatPercentage: "body_fat_percentage",
        ]

        XCTAssertEqual(HealthDataCatalog.quantityMetrics.count, 13)
        XCTAssertEqual(
            HealthDataCatalog.quantityMetrics.mapValues(\.metricType),
            expected
        )
    }

    func testReadTypesAreLimitedToFourCoreGroups() {
        XCTAssertEqual(HealthDataGroup.coreGroups, [.activity, .heart, .body, .sleep])

        XCTAssertEqual(
            identifiers(for: .activity),
            Set([
                HKQuantityTypeIdentifier.stepCount.rawValue,
                HKQuantityTypeIdentifier.distanceWalkingRunning.rawValue,
                HKQuantityTypeIdentifier.activeEnergyBurned.rawValue,
                HKQuantityTypeIdentifier.appleExerciseTime.rawValue,
                HKQuantityTypeIdentifier.appleStandTime.rawValue,
                HKWorkoutTypeIdentifier,
            ])
        )
        XCTAssertEqual(
            identifiers(for: .heart),
            Set([
                HKQuantityTypeIdentifier.heartRate.rawValue,
                HKQuantityTypeIdentifier.restingHeartRate.rawValue,
                HKQuantityTypeIdentifier.heartRateVariabilitySDNN.rawValue,
                HKQuantityTypeIdentifier.vo2Max.rawValue,
                HKQuantityTypeIdentifier.walkingHeartRateAverage.rawValue,
            ])
        )
        XCTAssertEqual(
            identifiers(for: .body),
            Set([
                HKQuantityTypeIdentifier.bodyMass.rawValue,
                HKQuantityTypeIdentifier.bodyMassIndex.rawValue,
                HKQuantityTypeIdentifier.bodyFatPercentage.rawValue,
            ])
        )
        XCTAssertEqual(
            identifiers(for: .sleep),
            Set([HKCategoryTypeIdentifier.sleepAnalysis.rawValue])
        )
    }

    func testEnhancedReadTypesAreOptInAndDisjointFromCore() {
        var expected: Set<String> = [
            HKQuantityTypeIdentifier.respiratoryRate.rawValue,
            HKQuantityTypeIdentifier.appleSleepingWristTemperature.rawValue,
            HKQuantityTypeIdentifier.oxygenSaturation.rawValue,
            HKQuantityTypeIdentifier.appleWalkingSteadiness.rawValue,
            HKQuantityTypeIdentifier.walkingSpeed.rawValue,
            HKQuantityTypeIdentifier.dietaryCaffeine.rawValue,
            HKQuantityTypeIdentifier.dietaryWater.rawValue,
            HKCategoryTypeIdentifier.mindfulSession.rawValue,
        ]
        if #available(iOS 18.0, *) {
            expected.insert(HKQuantityTypeIdentifier.workoutEffortScore.rawValue)
        }
        let core = Set(HealthDataGroup.coreGroups.flatMap { identifiers(for: $0) })
        XCTAssertEqual(identifiers(for: .optionalEnhanced), expected)
        XCTAssertTrue(core.isDisjoint(with: expected))
    }

    func testReadTypesExcludeAllDeferredHealthDataFamilies() {
        let requested = Set(
            HealthDataGroup.allCases.flatMap { identifiers(for: $0) }
        )
        let deferredIdentifiers: Set<String> = [
            "HKClinicalTypeIdentifierAllergyRecord",
            "HKDataTypeIdentifierMedicationDoseEvent",
            "HKClinicalTypeIdentifierLabResultRecord",
            "HKDataTypeIdentifierElectrocardiogram",
            "HKQuantityTypeIdentifierBloodGlucose",
            "HKCorrelationTypeIdentifierBloodPressure",
            "HKCategoryTypeIdentifierMenstrualFlow",
            "HKCategoryTypeIdentifierStateOfMind",
            "HKCategoryTypeIdentifierAbdominalCramps",
            "HKWorkoutRouteTypeIdentifier",
        ]

        XCTAssertTrue(requested.isDisjoint(with: deferredIdentifiers))
    }

    private func identifiers(for group: HealthDataGroup) -> Set<String> {
        Set(HealthDataCatalog.readTypes(for: group).map(\.identifier))
    }
}
