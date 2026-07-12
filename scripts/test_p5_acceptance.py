from pathlib import Path

from p5_acceptance import scan_forbidden


def write(root: Path, relative: str, text: str) -> None:
    path = root / relative
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8")


def test_scanner_rejects_healthkit_mutation(tmp_path: Path):
    write(
        tmp_path,
        "HealthBridge/Forbidden.swift",
        """
        HKHealthStore.save(sample)
        HKHealthStore().delete(sample)
        healthStore.deleteObjects(of: sampleType, predicate: predicate)
        """,
    )

    findings = scan_forbidden(tmp_path)

    assert sum("HealthKit mutation" in finding for finding in findings) == 3


def test_scanner_rejects_nonempty_share_authorization(tmp_path: Path):
    write(
        tmp_path,
        "HealthBridge/Authorization.swift",
        "try await store.requestAuthorization(toShare: shareTypes, read: readTypes)",
    )

    findings = scan_forbidden(tmp_path)

    assert any("non-empty HealthKit share authorization" in finding for finding in findings)


def test_scanner_accepts_explicit_empty_share_authorization(tmp_path: Path):
    write(
        tmp_path,
        "HealthBridge/Authorization.swift",
        "try await store.requestAuthorization(toShare: [], read: readTypes)",
    )

    assert scan_forbidden(tmp_path) == []


def test_scanner_rejects_deferred_healthkit_identifiers(tmp_path: Path):
    write(
        tmp_path,
        "HealthBridge/Deferred.swift",
        """
        let types = [
            HKQuantityTypeIdentifier.bloodGlucose,
            HKQuantityTypeIdentifier.bloodPressureSystolic,
            HKDataTypeIdentifier.electrocardiogram,
            HKCategoryTypeIdentifier.menstrualFlow,
            HKCategoryTypeIdentifier.stateOfMind,
            HKClinicalTypeIdentifier.medicationRecord
        ]
        """,
    )

    findings = scan_forbidden(tmp_path)

    assert sum("deferred HealthKit identifier" in finding for finding in findings) >= 6


def test_scanner_rejects_deferred_raw_identifier_strings_in_production(tmp_path: Path):
    write(
        tmp_path,
        "HealthBridge/RawIdentifier.swift",
        'let type = HKObjectType.quantityType(forIdentifier: '
        'HKQuantityTypeIdentifier(rawValue: "HKQuantityTypeIdentifierBloodGlucose"))',
    )

    findings = scan_forbidden(tmp_path)

    assert any("deferred HealthKit identifier" in finding for finding in findings)


def test_scanner_rejects_update_usage_cloud_sdk_and_package_dependency(tmp_path: Path):
    write(
        tmp_path,
        "HealthBridge/Info.plist",
        "<key>NSHealthUpdateUsageDescription</key>",
    )
    write(tmp_path, "HealthBridge/App.swift", "import FirebaseAnalytics")
    write(
        tmp_path,
        "HealthBridge.xcodeproj/project.pbxproj",
        "isa = XCRemoteSwiftPackageReference;",
    )

    findings = scan_forbidden(tmp_path)

    assert any("HealthKit update usage description" in finding for finding in findings)
    assert any("cloud or analytics SDK" in finding for finding in findings)
    assert any("third-party package dependency" in finding for finding in findings)


def test_scanner_rejects_public_hard_coded_origin_but_allows_local_origins(tmp_path: Path):
    write(
        tmp_path,
        "HealthBridge/Upload.swift",
        'let forbidden = "https://api.example.com/upload"\n'
        'let lan = "http://192.168.1.20:8000"\n'
        'let local = "https://health-mac.local:8443"\n'
        'let tailnet = "https://health-mac.example.ts.net"',
    )

    findings = scan_forbidden(tmp_path)

    assert sum("non-local hard-coded origin" in finding for finding in findings) == 1


def test_scanner_ignores_tests_comments_and_non_executable_documentation(tmp_path: Path):
    write(
        tmp_path,
        "HealthBridge/Safe.swift",
        """
        // HKHealthStore.save(sample)
        /* import FirebaseAnalytics
           https://api.example.com/upload */
        let explanation = "HealthKit mutation calls are forbidden"
        """,
    )
    write(
        tmp_path,
        "HealthBridgeTests/NegativeFixtureTests.swift",
        'let fixture = "HKHealthStore.save(sample) https://api.example.com/upload"',
    )
    write(
        tmp_path,
        "README.md",
        "Reject NSHealthUpdateUsageDescription and HKQuantityTypeIdentifier.bloodGlucose.",
    )

    assert scan_forbidden(tmp_path) == []
