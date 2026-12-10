import HealthKit
import XCTest
@testable import HealthBridge

final class HealthDataCatalogTests: XCTestCase {
    func testBackgroundSentinelsMatchEachGroupAndFrequency() {
        let expected: [HealthDataGroup: [String: HKUpdateFrequency]] = [
            .sleep: [HKCategoryTypeIdentifier.sleepAnalysis.rawValue: .immediate],
            .activity: [HKWorkoutTypeIdentifier: .immediate, HKQuantityTypeIdentifier.stepCount.rawValue: .hourly],
            .heart: [HKQuantityTypeIdentifier.restingHeartRate.rawValue: .hourly,
                     HKQuantityTypeIdentifier.heartRateVariabilitySDNN.rawValue: .hourly],
            .body: [HKQuantityTypeIdentifier.bodyMass.rawValue: .hourly],
        ]
        for (group, mapping) in expected {
            let sentinels = HealthDataCatalog.backgroundSentinels(for: [group])
            XCTAssertEqual(Dictionary(uniqueKeysWithValues: sentinels.map { ($0.sampleType.identifier, $0.frequency) }), mapping)
            XCTAssertTrue(Set(sentinels.map(\.sampleType)).isSubset(of: HealthDataCatalog.readTypes(for: group)))
        }
    }

    func testOptionalEnhancedAndEmptySelectionHaveNoBackgroundSentinels() {
        XCTAssertTrue(HealthDataCatalog.backgroundSentinels(for: [.optionalEnhanced]).isEmpty)
        XCTAssertTrue(HealthDataCatalog.backgroundSentinels(for: []).isEmpty)
    }

    func testBackgroundSentinelsFormADeduplicatedDeterministicUnion() {
        let groups = HealthDataGroup.allCases
        let expected = Set(groups.flatMap { HealthDataCatalog.backgroundSentinels(for: [$0]) })
        let sentinels = HealthDataCatalog.backgroundSentinels(for: Set(groups))
        XCTAssertEqual(Set(sentinels), expected)
        XCTAssertEqual(sentinels.count, Set(sentinels.map(\.sampleType)).count)
        XCTAssertEqual(sentinels.map(\.sampleType.identifier), sentinels.map(\.sampleType.identifier).sorted())
        XCTAssertEqual(sentinels, HealthDataCatalog.backgroundSentinels(for: Set(groups.reversed())))
        XCTAssertEqual(sentinels, HealthDataCatalog.backgroundSentinels(for: HealthDataGroup.coreGroups))
    }

    func testBackgroundDeliveryStateIsAtomicAndClearPreservesDeregistrationEvidence() throws {
        let suite = "HealthDataCatalogTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = HealthSelectionStore(userDefaults: defaults)
        XCTAssertEqual(store.backgroundDeliveryState, .clean)
        XCTAssertFalse(store.backgroundDeliveryEligible)
        store.clear()
        XCTAssertTrue(defaults.persistentDomain(forName: suite)?.isEmpty ?? true)
        for state in [BackgroundDeliveryPersistenceState.enabled, .disablePending] {
            store.setBackgroundDeliveryState(state)
            XCTAssertEqual(HealthSelectionStore(userDefaults: defaults).backgroundDeliveryState, state)
            XCTAssertEqual(store.backgroundDeliveryEligible, state == .enabled)
            XCTAssertEqual(store.backgroundDeliveryDisablePending, state == .disablePending)
            XCTAssertEqual(defaults.persistentDomain(forName: suite)?.count, 1)
            XCTAssertEqual(defaults.string(forKey: "health.backgroundDeliveryState"), state.rawValue)
            try store.saveSelectedGroups([.sleep])
            store.markAuthorizationRequested([.sleep])
            store.savePendingRelayMode(.personal)
            store.saveFamilyOnboarding(true)
            store.clear()
            XCTAssertEqual(store.backgroundDeliveryState, .disablePending)
            XCTAssertFalse(store.backgroundDeliveryEligible)
            XCTAssertEqual(defaults.persistentDomain(forName: suite)?.count, 1)
            store.setBackgroundDeliveryState(.clean)
            XCTAssertTrue(defaults.persistentDomain(forName: suite)?.isEmpty ?? true)
        }
    }

    func testLegacyBackgroundDeliveryFlagsMigrateToOneAuthoritativeKey() throws {
        let suite = "HealthDataCatalogTests.legacy.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        for pending in [false, true] {
            defaults.set(true, forKey: "health.backgroundDeliveryEligible")
            defaults.set(pending, forKey: "health.backgroundDeliveryDisablePending")
            let store = HealthSelectionStore(userDefaults: defaults)
            XCTAssertEqual(store.backgroundDeliveryState, pending ? .disablePending : .enabled)
            XCTAssertEqual(defaults.persistentDomain(forName: suite)?.count, 1)
            XCTAssertNil(defaults.object(forKey: "health.backgroundDeliveryEligible"))
            XCTAssertNil(defaults.object(forKey: "health.backgroundDeliveryDisablePending"))
            store.setBackgroundDeliveryState(.clean)
        }
    }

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
