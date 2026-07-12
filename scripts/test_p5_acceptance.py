from pathlib import Path

from p5_acceptance import scan_forbidden, verify_deliverables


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


def test_scanner_rejects_healthkit_store_alias_mutation(tmp_path: Path):
    write(
        tmp_path,
        "HealthBridge/Alias.swift",
        """
        import HealthKit
        let original = HKHealthStore()
        let store = original
        store.save(sample)
        store.delete(sample)
        """,
    )

    findings = scan_forbidden(tmp_path)

    assert sum("HealthKit mutation" in finding for finding in findings) == 2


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

    assert sum("HealthKit identifier" in finding for finding in findings) >= 6


def test_scanner_rejects_deferred_raw_identifier_strings_in_production(tmp_path: Path):
    write(
        tmp_path,
        "HealthBridge/RawIdentifier.swift",
        'let type = HKObjectType.quantityType(forIdentifier: '
        'HKQuantityTypeIdentifier(rawValue: "HKQuantityTypeIdentifierBloodGlucose"))',
    )

    findings = scan_forbidden(tmp_path)

    assert any("HealthKit identifier" in finding for finding in findings)


def test_scanner_rejects_any_quantity_identifier_outside_frozen_core(tmp_path: Path):
    write(
        tmp_path,
        "HealthBridge/ExpandedCatalog.swift",
        "let type = HKQuantityTypeIdentifier.respiratoryRate",
    )

    findings = scan_forbidden(tmp_path)

    assert any("HealthKit identifier outside frozen core" in finding for finding in findings)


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
        """
        isa = XCRemoteSwiftPackageReference;
        path = System/Library/Frameworks/AcmeTelemetry.framework;
        """,
    )

    findings = scan_forbidden(tmp_path)

    assert any("HealthKit update usage description" in finding for finding in findings)
    assert any("cloud or analytics SDK" in finding for finding in findings)
    assert any("third-party package dependency" in finding for finding in findings)
    assert any("unknown explicit framework dependency" in finding for finding in findings)


def test_scanner_does_not_misclassify_latest_production_file_as_test(tmp_path: Path):
    write(
        tmp_path,
        "HealthBridge/LatestUploader.swift",
        """
        import AcmeTelemetry
        let origin = "https://api.example.com/\\(path)"
        """,
    )

    findings = scan_forbidden(tmp_path)

    assert any("unknown production framework import" in finding for finding in findings)
    assert any("non-local hard-coded origin" in finding for finding in findings)


def test_scanner_rejects_public_hard_coded_origin_but_allows_local_origins(tmp_path: Path):
    write(
        tmp_path,
        "HealthBridge/Upload.swift",
        'let forbidden = "https://api.example.com/upload"\n'
        'let lan = "http://192.168.1.20:8000"\n'
        'let local = "https://health-mac.local:8443"\n'
        'let tailnet = "https://health-mac.example.ts.net"\n'
        'let localPath = "https://health-mac.local/\\(path)"',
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


def test_verify_deliverables_requires_protected_file_store(tmp_path: Path):
    findings = verify_deliverables(tmp_path)

    assert "missing required deliverable: HealthBridge/Persistence/ProtectedFileStore.swift" in findings


def test_verify_deliverables_rejects_comment_only_protection_evidence(tmp_path: Path):
    write(
        tmp_path,
        "HealthBridge/Persistence/ProtectedFileStore.swift",
        """
        // .protectionKey: FileProtectionType.complete
        // values.isExcludedFromBackup = true
        struct ProtectedFileStore {}
        """,
    )

    findings = verify_deliverables(tmp_path)

    assert "protected persistence does not use complete file protection" in findings
    assert "protected persistence is not excluded from backup" in findings


def test_verify_deliverables_rejects_wrong_client_method_path_pairing(tmp_path: Path):
    write(
        tmp_path,
        "HealthBridge/Sync/HealthServerClient.swift",
        """
        private static let ingestTarget = "/api/v1/mobile/ingest-batch"
        private static let syncStatusPath = "/api/v1/mobile/sync-status"
        func upload() {
            signedRequest(method: "GET", target: Self.ingestTarget)
        }
        func fetchSyncStatus() {
            signedRequest(method: "POST", target: Self.syncStatusPath)
        }
        """,
    )

    findings = verify_deliverables(tmp_path)

    assert "health-server upload is not POST to the exact ingest endpoint" in findings
    assert "health-server status is not GET from the exact sync-status endpoint" in findings


def test_verify_deliverables_rejects_comment_only_endpoint_evidence(tmp_path: Path):
    write(
        tmp_path,
        "HealthBridge/Sync/HealthServerClient.swift",
        """
        // signedRequest(method: "POST", target: Self.ingestTarget)
        // private static let ingestTarget = "/api/v1/mobile/ingest-batch"
        // signedRequest(method: "GET", target: Self.syncStatusPath)
        // private static let syncStatusPath = "/api/v1/mobile/sync-status"
        struct HealthServerClient {}
        """,
    )

    findings = verify_deliverables(tmp_path)

    assert "health-server upload is not POST to the exact ingest endpoint" in findings
    assert "health-server status is not GET from the exact sync-status endpoint" in findings


def test_verify_deliverables_requires_dynamic_urls_to_pass_local_validator(tmp_path: Path):
    write(
        tmp_path,
        "HealthBridge/App/AppModel.swift",
        "// LocalServerURLValidator.validate(serverURL)",
    )
    write(
        tmp_path,
        "HealthBridge/Persistence/PairingStore.swift",
        """
        // LocalServerURLValidator.validate(configuration.serverURL.absoluteString)
        // LocalServerURLValidator.validate(rawServerURL)
        struct PairingStore {}
        """,
    )

    findings = verify_deliverables(tmp_path)

    assert "user-entered server URL bypasses LocalServerURLValidator" in findings
    assert "persisted server URL bypasses LocalServerURLValidator" in findings
