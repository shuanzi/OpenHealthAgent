import os
import plistlib
import shutil
import subprocess
from pathlib import Path

from p5_acceptance import (
    _is_local_url,
    _production_test_source_membership_findings,
    scan_forbidden,
    verify_deliverables,
)


def write(root: Path, relative: str, text: str) -> None:
    path = root / relative
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8")


def test_system_sqlite_import_is_allowed(tmp_path: Path):
    write(tmp_path, "HealthBridge/Persistence/State.swift", "import SQLite3\n")
    assert scan_forbidden(tmp_path) == []


def test_third_party_sqlite_imports_remain_forbidden(tmp_path: Path):
    for module in ("SQLite", "GRDB"):
        write(tmp_path, "HealthBridge/Persistence/State.swift", f"import {module}\n")
        findings = scan_forbidden(tmp_path)
        assert any("unknown production framework import" in finding for finding in findings)


def test_ios_healthbridge_check_runs_python_acceptance_without_macos_or_xcode(
    tmp_path: Path,
):
    repository = Path(__file__).resolve().parents[1]
    make = shutil.which("make")
    assert make is not None

    write(tmp_path, "bin/uname", "#!/bin/sh\nprintf '%s\\n' Linux\n")
    write(
        tmp_path,
        "bin/python3",
        "#!/bin/sh\nprintf '%s\\n' \"$*\" >> \"$PYTHON_CALLS_LOG\"\n",
    )
    for executable in (tmp_path / "bin").iterdir():
        executable.chmod(0o755)

    calls_log = tmp_path / "python-calls.log"
    environment = os.environ.copy()
    environment["PATH"] = str(tmp_path / "bin")
    environment["PYTHON_CALLS_LOG"] = str(calls_log)

    result = subprocess.run(
        [make, "ios-healthbridge-check"],
        cwd=repository,
        env=environment,
        capture_output=True,
        text=True,
    )

    assert result.returncode == 0, result.stdout + result.stderr
    assert "Skipping iOS Simulator tests" in result.stdout
    assert calls_log.read_text(encoding="utf-8").splitlines() == [
        "-m pytest scripts/test_p5_acceptance.py -v",
        "scripts/p5_acceptance.py",
    ]


def unimplemented_plutil(*args, **kwargs):
    return subprocess.CompletedProcess(
        args[0],
        returncode=1,
        stdout="",
        stderr="Unimplemented",
    )


def membership_project(
    *,
    root_children: str = "SOURCE_GROUP",
    project_targets: str = "PROD_TARGET",
    extra_objects: str = "",
    group_objects: str = """
        SOURCE_GROUP /* Sources */ = {
            isa = PBXGroup;
            children = ( SOURCE_FILE /* Source.swift */, );
            path = HealthBridge;
            sourceTree = "<group>";
        };
    """,
    file_object: str = """
        SOURCE_FILE /* Source.swift */ = {
            isa = PBXFileReference;
            path = Source.swift;
            sourceTree = "<group>";
        };
    """,
) -> str:
    root_child_entries = f"{root_children}," if root_children else ""
    project_target_entries = f"{project_targets}," if project_targets else ""
    return f"""
        {{
            archiveVersion = 1;
            objects = {{
                PROJECT /* Project object */ = {{
                    isa = PBXProject;
                    mainGroup = ROOT_GROUP;
                    targets = ( {project_target_entries} );
                }};
                ROOT_GROUP /* Root */ = {{
                    isa = PBXGroup;
                    children = ( {root_child_entries} );
                    sourceTree = "<group>";
                }};
                PROD_TARGET /* HealthBridge */ = {{
                    isa = PBXNativeTarget;
                    buildPhases = ( PROD_SOURCES /* Sources */, );
                    name = HealthBridge;
                    productType = "com.apple.product-type.application";
                }};
                SOURCE_BUILD /* Source.swift in Sources */ = {{
                    isa = PBXBuildFile;
                    fileRef = SOURCE_FILE /* Source.swift */;
                }};
                PROD_SOURCES /* Sources */ = {{
                    isa = PBXSourcesBuildPhase;
                    files = ( SOURCE_BUILD /* Source.swift in Sources */, );
                }};
                {group_objects}
                {file_object}
                {extra_objects}
            }};
            rootObject = PROJECT;
        }}
    """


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


def test_scanner_does_not_exclude_production_files_named_like_tests(tmp_path: Path):
    write(
        tmp_path,
        "HealthBridge/SensitiveTests.swift",
        "let store = HKHealthStore(); store.save(sample)",
    )
    write(
        tmp_path,
        "HealthBridge/FeatureTests/Uploader.swift",
        'let origin = "https://api.example.com"',
    )
    write(
        tmp_path,
        "Tests/ScannerFixture.swift",
        'let ignored = "https://api.example.com"',
    )

    findings = scan_forbidden(tmp_path)

    assert any("SensitiveTests.swift" in finding for finding in findings)
    assert any("FeatureTests/Uploader.swift" in finding for finding in findings)
    assert not any("ScannerFixture.swift" in finding for finding in findings)


def test_scanner_rejects_dynamic_and_typed_shorthand_identifiers(tmp_path: Path):
    write(
        tmp_path,
        "HealthBridge/DynamicTypes.swift",
        """
        let raw = HKQuantityTypeIdentifier(rawValue: suppliedIdentifier)
        let quantity: HKQuantityTypeIdentifier = .respiratoryRate
        let category: HKCategoryTypeIdentifier = .menstrualFlow
        let created = HKObjectType.quantityType(forIdentifier: raw)
        """,
    )

    findings = scan_forbidden(tmp_path)

    assert sum("HealthKit identifier cannot be proven allowlisted" in item for item in findings) >= 2
    assert sum("HealthKit identifier outside frozen core" in item for item in findings) >= 2


def test_scanner_accepts_provable_frozen_identifier_forms(tmp_path: Path):
    write(
        tmp_path,
        "HealthBridge/CoreTypes.swift",
        """
        let raw = HKQuantityTypeIdentifier(rawValue: "HKQuantityTypeIdentifierStepCount")
        let quantity: HKQuantityTypeIdentifier = .stepCount
        let category: HKCategoryTypeIdentifier = .sleepAnalysis
        let created = HKObjectType.quantityType(forIdentifier: .heartRate)
        """,
    )

    assert scan_forbidden(tmp_path) == []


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


def test_scanner_rejects_insecure_tailnet_origin_but_allows_https_tailnet(tmp_path: Path):
    write(
        tmp_path,
        "HealthBridge/Tailnet.swift",
        'let insecure = "http://health-mac.example.ts.net"\n'
        'let secure = "https://health-mac.example.ts.net"',
    )

    findings = scan_forbidden(tmp_path)

    assert sum("non-local hard-coded origin" in finding for finding in findings) == 1


def test_scanner_evaluates_interpolated_and_concatenated_url_constants(tmp_path: Path):
    write(
        tmp_path,
        "HealthBridge/Origins.swift",
        r'''
        let publicHost = "api.example.com"
        let interpolated = "https://\(publicHost)/upload"
        let concatenated = "https://" + "api.example.com" + "/upload"
        let localHost = "health-mac.local"
        let allowed = "https://" + localHost + "/upload"
        let forwardAllowed = "https://" + forwardHost + "/upload"
        let forwardHost = "health-forward.local"
        let unknownHost = "https://\(runtimeHost)/upload"
        ''',
    )

    findings = scan_forbidden(tmp_path)

    assert sum("non-local hard-coded origin" in finding for finding in findings) == 3


def test_scanner_splits_semicolon_and_multiline_string_statements(tmp_path: Path):
    write(
        tmp_path,
        "HealthBridge/StatementOrigins.swift",
        r'''
        let scheme = "https"; let semicolonURL = "\(scheme)://api.example.com"
        let multilineURL =
            "https"
            + "://api.example.com"
        ''',
    )

    findings = scan_forbidden(tmp_path)

    assert sum("non-local hard-coded origin" in finding for finding in findings) == 2


def test_scanner_uses_final_binding_value_for_known_local_interpolation(tmp_path: Path):
    write(
        tmp_path,
        "HealthBridge/LocalBinding.swift",
        r'''
        let host = "health-mac.local"
        let url = "https://\(host)/upload"
        ''',
    )

    assert scan_forbidden(tmp_path) == []


def test_static_local_url_boundary_matches_runtime_network_classes():
    allowed = [
        "http://localhost:8000",
        "http://127.0.0.1",
        "http://10.0.0.1",
        "http://172.16.0.1",
        "http://172.31.255.255",
        "http://192.168.1.20",
        "http://[::1]",
        "http://[fc00::1]",
        "http://[fdff:ffff::1]",
        "http://[fe80::1]",
        "http://[fe80::1%25en0]",
        "https://health-mac.local",
        "https://health-mac.example.ts.net",
    ]
    rejected = [
        "http://0.0.0.0",
        "http://169.254.1.1",
        "http://198.18.0.1",
        "http://192.0.2.1",
        "http://[::]",
        "http://[2001:db8::1]",
        "http://health-mac.example.ts.net",
    ]

    assert all(_is_local_url(value) for value in allowed)
    assert not any(_is_local_url(value) for value in rejected)


def test_scanner_rejects_all_unapproved_binary_dependency_forms(tmp_path: Path):
    write(
        tmp_path,
        "HealthBridge.xcodeproj/project.pbxproj",
        """
        path = Acme.framework;
        path = Acme.xcframework;
        path = libAcme.a;
        OTHER_LDFLAGS = "-lAcme -framework AcmeKit";
        """,
    )

    findings = scan_forbidden(tmp_path)

    assert any("unknown explicit framework dependency" in item for item in findings)
    assert any("xcframework dependency" in item for item in findings)
    assert any("static library dependency" in item for item in findings)
    assert any("linker library dependency" in item for item in findings)
    assert any("unknown linker framework dependency" in item for item in findings)


def test_scanner_allows_standard_xctest_framework_reference(tmp_path: Path):
    write(
        tmp_path,
        "HealthBridge.xcodeproj/project.pbxproj",
        "path = System/Library/Frameworks/XCTest.framework;",
    )

    assert scan_forbidden(tmp_path) == []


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


def test_verify_deliverables_rejects_test_directory_swift_in_production_sources(tmp_path: Path):
    write(tmp_path, "HealthBridgeTests/Forbidden.swift", "HKHealthStore().save(sample)")
    write(
        tmp_path,
        "HealthBridge.xcodeproj/project.pbxproj",
        membership_project(
            group_objects="""
                SOURCE_GROUP /* Sources */ = {
                    isa = PBXGroup;
                    children = ( SOURCE_FILE /* Forbidden.swift */, );
                    path = HealthBridgeTests;
                    sourceTree = "<group>";
                };
            """,
            file_object="""
                SOURCE_FILE /* Forbidden.swift */ = {
                    isa = PBXFileReference;
                    path = Forbidden.swift;
                    sourceTree = "<group>";
                };
            """,
        ),
    )

    findings = verify_deliverables(tmp_path)

    assert any(
        "test-directory Swift belongs to production HealthBridge target" in finding
        and "Forbidden.swift" in finding
        for finding in findings
    )


def test_verify_deliverables_rejects_checked_in_single_line_test_build_file_in_production_sources(
):
    repository = Path(__file__).resolve().parents[1]
    project = (
        repository / "apps/ios-healthbridge/HealthBridge.xcodeproj/project.pbxproj"
    ).read_text(encoding="utf-8")
    production_entry = (
        "A1000000000000000000002F /* HealthBridgeApp.swift in Sources */,"
    )
    poisoned = project.replace(
        production_entry,
        production_entry
        + "\n\t\t\t\tA1000000000000000000007B /* AppModelTests.swift in Sources */,",
        1,
    )
    assert poisoned != project
    findings = _production_test_source_membership_findings(
        repository / "apps/ios-healthbridge",
        poisoned,
    )

    assert any(
        "HealthBridgeTests/AppModelTests.swift" in finding
        and "test-directory Swift belongs to production HealthBridge target" in finding
        for finding in findings
    )


def test_verify_deliverables_accepts_checked_in_project_source_paths():
    repository = Path(__file__).resolve().parents[1]
    app_root = repository / "apps/ios-healthbridge"
    project = (app_root / "HealthBridge.xcodeproj/project.pbxproj").read_text(
        encoding="utf-8"
    )

    assert _production_test_source_membership_findings(app_root, project) == []


def test_membership_falls_back_when_plutil_is_unimplemented(
    monkeypatch,
):
    repository = Path(__file__).resolve().parents[1]
    app_root = repository / "apps/ios-healthbridge"
    project = (app_root / "HealthBridge.xcodeproj/project.pbxproj").read_text(
        encoding="utf-8"
    )

    monkeypatch.setattr("p5_acceptance.subprocess.run", unimplemented_plutil)

    assert _production_test_source_membership_findings(app_root, project) == []


def test_membership_fallback_accepts_implicit_root_dictionary(
    tmp_path: Path,
    monkeypatch,
):
    monkeypatch.setattr("p5_acceptance.subprocess.run", unimplemented_plutil)

    findings = _production_test_source_membership_findings(tmp_path, "objects = {};")

    assert "cannot verify production HealthBridge target membership" in findings
    assert not any("cannot parse Xcode project" in finding for finding in findings)


def test_verify_deliverables_ignores_comment_fields_in_build_file(tmp_path: Path):
    write(tmp_path, "HealthBridge/Source.swift", "let value = 1")
    project = membership_project().replace(
        "fileRef = SOURCE_FILE /* Source.swift */;",
        "/* fileRef = MISSING_FILE; */ fileRef = SOURCE_FILE /* Source.swift */;",
        1,
    )

    assert _production_test_source_membership_findings(tmp_path, project) == []


def test_verify_deliverables_ignores_nested_dictionary_fields(tmp_path: Path):
    write(tmp_path, "HealthBridge/Source.swift", "let value = 1")
    project = membership_project().replace(
        "fileRef = SOURCE_FILE /* Source.swift */;",
        "settings = { fileRef = MISSING_FILE; }; "
        "fileRef = SOURCE_FILE /* Source.swift */;",
        1,
    )

    assert _production_test_source_membership_findings(tmp_path, project) == []


def test_verify_deliverables_uses_only_targets_reachable_from_root_project(
    tmp_path: Path,
):
    write(tmp_path, "HealthBridge/Source.swift", "let value = 1")
    project = membership_project(
        extra_objects="""
            ORPHAN_TARGET /* HealthBridge */ = {
                isa = PBXNativeTarget;
                buildPhases = ( ORPHAN_SOURCES, );
                name = HealthBridge;
                productType = "com.apple.product-type.application";
            };
            ORPHAN_SOURCES = {
                isa = PBXSourcesBuildPhase;
                files = ( );
            };
        """
    )

    assert _production_test_source_membership_findings(tmp_path, project) == []


def test_verify_deliverables_accepts_quoted_production_target_name(tmp_path: Path):
    write(tmp_path, "HealthBridge/Source.swift", "let value = 1")
    project = membership_project().replace(
        "name = HealthBridge;",
        'name = "HealthBridge";',
        1,
    )

    assert _production_test_source_membership_findings(tmp_path, project) == []


def test_verify_deliverables_parses_arrays_without_trailing_commas(tmp_path: Path):
    write(tmp_path, "HealthBridgeTests/Source.swift", "let value = 1")
    project = membership_project(
        group_objects="""
            SOURCE_GROUP /* Sources */ = {
                isa = PBXGroup;
                children = ( SOURCE_FILE /* Source.swift */ );
                path = HealthBridgeTests;
                sourceTree = "<group>";
            };
        """
    ).replace(
        "files = ( SOURCE_BUILD /* Source.swift in Sources */, );",
        "files = ( SOURCE_BUILD /* Source.swift in Sources */ );",
        1,
    )

    findings = _production_test_source_membership_findings(tmp_path, project)

    assert any("test-directory Swift belongs" in finding for finding in findings)


def test_verify_deliverables_recognizes_uppercase_swift_extension(tmp_path: Path):
    write(tmp_path, "HealthBridgeTests/Source.SWIFT", "let value = 1")
    project = membership_project(
        group_objects="""
            SOURCE_GROUP /* Sources */ = {
                isa = PBXGroup;
                children = ( SOURCE_FILE /* Source.SWIFT */, );
                path = HealthBridgeTests;
                sourceTree = "<group>";
            };
        """,
        file_object="""
            SOURCE_FILE /* Source.SWIFT */ = {
                isa = PBXFileReference;
                lastKnownFileType = sourcecode.swift;
                path = Source.SWIFT;
                sourceTree = "<group>";
            };
        """,
    )

    findings = _production_test_source_membership_findings(tmp_path, project)

    assert any("test-directory Swift belongs" in finding for finding in findings)


def test_verify_deliverables_fails_closed_for_duplicate_file_ref_key(tmp_path: Path):
    write(tmp_path, "HealthBridge/Source.swift", "let value = 1")
    project = membership_project().replace(
        "fileRef = SOURCE_FILE /* Source.swift */;",
        "fileRef = SOURCE_FILE /* Source.swift */; fileRef = OTHER_FILE;",
        1,
    )

    findings = _production_test_source_membership_findings(tmp_path, project)

    assert any("duplicate critical field fileRef" in finding for finding in findings)


def test_verify_deliverables_fails_closed_for_duplicate_path_key(tmp_path: Path):
    write(tmp_path, "HealthBridge/Source.swift", "let value = 1")
    project = membership_project().replace(
        "path = Source.swift;",
        "path = Source.swift; path = Other.swift;",
        1,
    )

    findings = _production_test_source_membership_findings(tmp_path, project)

    assert any("duplicate critical field path" in finding for finding in findings)


def test_verify_deliverables_fails_closed_for_duplicate_object_id(tmp_path: Path):
    write(tmp_path, "HealthBridge/Source.swift", "let value = 1")
    project = membership_project(
        extra_objects="""
            SOURCE_FILE = {
                isa = PBXFileReference;
                path = Other.swift;
                sourceTree = "<group>";
            };
        """
    )

    findings = _production_test_source_membership_findings(tmp_path, project)

    assert any("duplicate object ID SOURCE_FILE" in finding for finding in findings)


def test_verify_deliverables_checks_logical_path_before_resolving_root_symlink(
    tmp_path: Path,
):
    write(tmp_path, "HealthBridge/Source.swift", "let value = 1")
    link = tmp_path / "HealthBridgeTests/Source.swift"
    link.parent.mkdir(parents=True, exist_ok=True)
    link.symlink_to(tmp_path / "HealthBridge/Source.swift")
    project = membership_project(
        group_objects="""
            SOURCE_GROUP /* Sources */ = {
                isa = PBXGroup;
                children = ( SOURCE_FILE /* Source.swift */, );
                path = HealthBridgeTests;
                sourceTree = "<group>";
            };
        """
    )

    findings = _production_test_source_membership_findings(tmp_path, project)

    assert any("test-directory Swift belongs" in finding for finding in findings)


def test_verify_deliverables_rejects_casefolded_test_directory_in_production(
    tmp_path: Path,
):
    write(tmp_path, "healthbridgetests/Source.swift", "let value = 1")
    project = membership_project(
        group_objects="""
            SOURCE_GROUP /* Sources */ = {
                isa = PBXGroup;
                children = ( SOURCE_FILE /* Source.swift */, );
                path = healthbridgetests;
                sourceTree = "<group>";
            };
        """
    )

    findings = _production_test_source_membership_findings(tmp_path, project)

    assert any(
        "test-directory Swift belongs to production HealthBridge target" in finding
        for finding in findings
    )


def test_verify_deliverables_fails_closed_when_source_file_has_multiple_parent_groups(
    tmp_path: Path,
):
    write(tmp_path, "First/Source.swift", "let value = 1")
    write(tmp_path, "Second/Source.swift", "let value = 1")
    project = membership_project(
        root_children="FIRST_GROUP, SECOND_GROUP",
        group_objects="""
            FIRST_GROUP /* First */ = {
                isa = PBXGroup;
                children = ( SOURCE_FILE /* Source.swift */, );
                path = First;
                sourceTree = "<group>";
            };
            SECOND_GROUP /* Second */ = {
                isa = PBXGroup;
                children = ( SOURCE_FILE /* Source.swift */, );
                path = Second;
                sourceTree = "<group>";
            };
        """,
    )

    findings = _production_test_source_membership_findings(tmp_path, project)

    assert any("ambiguous parent groups" in finding for finding in findings)


def test_verify_deliverables_fails_closed_when_source_file_has_no_parent_group(
    tmp_path: Path,
):
    write(tmp_path, "Source.swift", "let value = 1")
    project = membership_project(
        root_children="",
        group_objects="",
        file_object="""
            SOURCE_FILE /* Source.swift */ = {
                isa = PBXFileReference;
                path = Source.swift;
                sourceTree = SOURCE_ROOT;
            };
        """,
    )

    findings = _production_test_source_membership_findings(tmp_path, project)

    assert any("missing parent group" in finding for finding in findings)


def test_verify_deliverables_fails_closed_when_source_file_path_is_missing(
    tmp_path: Path,
):
    write(tmp_path, "HealthBridge/Source.swift", "let value = 1")
    project = membership_project(
        file_object="""
            SOURCE_FILE /* Source.swift */ = {
                isa = PBXFileReference;
                sourceTree = "<group>";
            };
        """
    )

    findings = _production_test_source_membership_findings(tmp_path, project)

    assert any("missing path" in finding for finding in findings)


def test_verify_deliverables_fails_closed_for_parent_traversal_outside_project(
    tmp_path: Path,
):
    outside_name = f"{tmp_path.name}-outside.swift"
    outside = tmp_path.parent / outside_name
    outside.write_text("let value = 1", encoding="utf-8")
    project = membership_project(
        file_object=f"""
            SOURCE_FILE /* Source.swift */ = {{
                isa = PBXFileReference;
                path = ../{outside_name};
                sourceTree = SOURCE_ROOT;
            }};
        """
    )

    findings = _production_test_source_membership_findings(tmp_path, project)

    assert any("escapes project root" in finding for finding in findings)


def test_verify_deliverables_fails_closed_for_symlink_outside_project(tmp_path: Path):
    outside = tmp_path.parent / f"{tmp_path.name}-symlink-target.swift"
    outside.write_text("let value = 1", encoding="utf-8")
    link = tmp_path / "HealthBridge/Source.swift"
    link.parent.mkdir(parents=True, exist_ok=True)
    link.symlink_to(outside)
    project = membership_project()

    findings = _production_test_source_membership_findings(tmp_path, project)

    assert any("escapes project root through symlink" in finding for finding in findings)


def test_verify_deliverables_accepts_source_root_file_with_proven_group_ownership(
    tmp_path: Path,
):
    write(tmp_path, "Source.swift", "let value = 1")
    project = membership_project(
        file_object="""
            SOURCE_FILE /* Source.swift */ = {
                isa = PBXFileReference;
                path = Source.swift;
                sourceTree = SOURCE_ROOT;
            };
        """
    )

    assert _production_test_source_membership_findings(tmp_path, project) == []


def test_verify_deliverables_fails_closed_for_unknown_source_tree(tmp_path: Path):
    write(tmp_path, "HealthBridge/Source.swift", "let value = 1")
    project = membership_project(
        file_object="""
            SOURCE_FILE /* Source.swift */ = {
                isa = PBXFileReference;
                path = Source.swift;
                sourceTree = SDKROOT;
            };
        """
    )

    findings = _production_test_source_membership_findings(tmp_path, project)

    assert any("unsupported sourceTree" in finding for finding in findings)


def test_verify_deliverables_fails_closed_for_group_cycle(tmp_path: Path):
    write(tmp_path, "Source.swift", "let value = 1")
    project = membership_project(
        root_children="",
        group_objects="""
            FIRST_GROUP /* First */ = {
                isa = PBXGroup;
                children = ( SECOND_GROUP /* Second */, SOURCE_FILE /* Source.swift */, );
                sourceTree = "<group>";
            };
            SECOND_GROUP /* Second */ = {
                isa = PBXGroup;
                children = ( FIRST_GROUP /* First */, );
                sourceTree = "<group>";
            };
        """,
    )

    findings = _production_test_source_membership_findings(tmp_path, project)

    assert any("group cycle" in finding for finding in findings)


def test_verify_deliverables_fails_closed_when_production_target_cannot_be_parsed(
    tmp_path: Path,
):
    write(tmp_path, "HealthBridge.xcodeproj/project.pbxproj", "objects = {};")

    findings = verify_deliverables(tmp_path)

    assert "cannot verify production HealthBridge target membership" in findings


def test_verify_deliverables_fails_closed_when_production_sources_phase_is_missing(
    tmp_path: Path,
):
    write(
        tmp_path,
        "HealthBridge.xcodeproj/project.pbxproj",
        membership_project().replace(
            "buildPhases = ( PROD_SOURCES /* Sources */, );",
            "buildPhases = ( MISSING_SOURCES /* Sources */, );",
            1,
        ),
    )

    findings = verify_deliverables(tmp_path)

    assert "cannot verify production HealthBridge Sources phase" in findings


def test_verify_deliverables_fails_closed_for_broken_build_file_reference_chain(
    tmp_path: Path,
):
    write(
        tmp_path,
        "HealthBridge.xcodeproj/project.pbxproj",
        membership_project().replace(
            "files = ( SOURCE_BUILD /* Source.swift in Sources */, );",
            "files = ( MISSING_BUILD_FILE /* Missing.swift in Sources */, );",
            1,
        ),
    )

    findings = verify_deliverables(tmp_path)

    assert any(
        "cannot verify production source build-file MISSING_BUILD_FILE" in finding
        for finding in findings
    )


def test_verify_deliverables_fails_closed_for_missing_file_reference_object(
    tmp_path: Path,
):
    write(
        tmp_path,
        "HealthBridge.xcodeproj/project.pbxproj",
        membership_project().replace(
            "fileRef = SOURCE_FILE /* Source.swift */;",
            "fileRef = MISSING_FILE_REF /* Missing.swift */;",
            1,
        ),
    )

    findings = verify_deliverables(tmp_path)

    assert any(
        "cannot verify production source file-reference MISSING_FILE_REF" in finding
        for finding in findings
    )


def write_info_plist(root: Path, values: dict) -> None:
    path = root / "HealthBridge/Info.plist"
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("wb") as stream:
        plistlib.dump(values, stream)


def test_verify_deliverables_requires_narrow_local_network_ats_exception(tmp_path: Path):
    write_info_plist(tmp_path, {})

    findings = verify_deliverables(tmp_path)

    assert "Info.plist does not enable ATS local networking" in findings


def test_verify_deliverables_rejects_false_local_networking_ats_key(tmp_path: Path):
    write_info_plist(
        tmp_path,
        {"NSAppTransportSecurity": {"NSAllowsLocalNetworking": False}},
    )

    findings = verify_deliverables(tmp_path)

    assert "Info.plist does not enable ATS local networking" in findings


def test_verify_deliverables_rejects_arbitrary_ats_loads(tmp_path: Path):
    write_info_plist(
        tmp_path,
        {
            "NSAppTransportSecurity": {
                "NSAllowsLocalNetworking": True,
                "NSAllowsArbitraryLoads": True,
            }
        },
    )

    findings = verify_deliverables(tmp_path)

    assert "Info.plist enables arbitrary ATS loads" in findings


def test_verify_deliverables_rejects_non_boolean_arbitrary_ats_loads(tmp_path: Path):
    write_info_plist(
        tmp_path,
        {
            "NSAppTransportSecurity": {
                "NSAllowsLocalNetworking": True,
                "NSAllowsArbitraryLoads": "false",
            }
        },
    )

    findings = verify_deliverables(tmp_path)

    assert "Info.plist enables arbitrary ATS loads" in findings


def test_verify_deliverables_accepts_only_local_networking_ats_key(tmp_path: Path):
    write_info_plist(
        tmp_path,
        {
            "NSAppTransportSecurity": {
                "NSAllowsLocalNetworking": True,
                "NSAllowsArbitraryLoads": False,
            }
        },
    )

    findings = verify_deliverables(tmp_path)

    assert "Info.plist does not enable ATS local networking" not in findings
    assert "Info.plist enables arbitrary ATS loads" not in findings


def test_verify_deliverables_rejects_malformed_info_plist(tmp_path: Path):
    write(tmp_path, "HealthBridge/Info.plist", "not a property list")

    findings = verify_deliverables(tmp_path)

    assert "Info.plist is not a valid property list" in findings


def test_verify_deliverables_rejects_non_dictionary_info_plist(tmp_path: Path):
    path = tmp_path / "HealthBridge/Info.plist"
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("wb") as stream:
        plistlib.dump([], stream)

    findings = verify_deliverables(tmp_path)

    assert "Info.plist does not enable ATS local networking" in findings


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


def test_rm4_library_exception_is_exact():
    from p5_acceptance import _approved_relay_package, APP_ROOT
    project = (APP_ROOT / "HealthBridge.xcodeproj/project.pbxproj").read_text()
    assert _approved_relay_package(project)
    assert not _approved_relay_package(project.replace("../../packages/relay-security", "../../packages/untrusted"))
    assert not _approved_relay_package(project.replace("productName = RelayPhone", "productName = MacSyntheticWorker"))
    assert not _approved_relay_package(project.replace("isa = XCLocalSwiftPackageReference", "isa = XCRemoteSwiftPackageReference"))


def test_rm4_package_manifest_rejects_transitive_external_dependency():
    from p5_acceptance import _relay_manifest_findings, ROOT
    manifest = (ROOT / "packages/relay-security/Package.swift").read_text()
    assert not _relay_manifest_findings(manifest)
    assert _relay_manifest_findings(manifest + '\n.package(url: "https://example.invalid/sdk", from: "1.0.0")')
    assert _relay_manifest_findings(manifest.replace('dependencies: ["RelaySecurity"]', 'dependencies: ["RelaySecurity", "Injected"]'))
