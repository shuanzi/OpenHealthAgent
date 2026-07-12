#!/usr/bin/env python3
"""Static P5 iOS HealthBridge acceptance checks.

The executable Xcode tests remain the behavioral gate.  This scanner protects
the frozen privacy boundary and verifies that the expected P5 deliverables are
present without treating tests, comments, or documentation as production code.
"""

from __future__ import annotations

import ipaddress
import re
import sys
from pathlib import Path
from urllib.parse import urlsplit


ROOT = Path(__file__).resolve().parents[1]
APP_ROOT = ROOT / "apps" / "ios-healthbridge"

REQUIRED_FILES = (
    "HealthBridge.xcodeproj/project.pbxproj",
    "HealthBridge.xcodeproj/xcshareddata/xcschemes/HealthBridge.xcscheme",
    "HealthBridge/Info.plist",
    "HealthBridge/HealthBridge.entitlements",
    "HealthBridge/App/HealthBridgeApp.swift",
    "HealthBridge/App/AppModel.swift",
    "HealthBridge/HealthKit/HealthAuthorizationManager.swift",
    "HealthBridge/HealthKit/HealthDataCatalog.swift",
    "HealthBridge/HealthKit/HealthKitReader.swift",
    "HealthBridge/HealthKit/HealthStoreAdapter.swift",
    "HealthBridge/Persistence/FileOutboxStore.swift",
    "HealthBridge/Persistence/HealthStateStore.swift",
    "HealthBridge/Persistence/KeychainSecretStore.swift",
    "HealthBridge/Persistence/ProtectedFileStore.swift",
    "HealthBridge/Persistence/PairingStore.swift",
    "HealthBridge/Sync/HealthServerClient.swift",
    "HealthBridge/Sync/LocalServerURLValidator.swift",
    "HealthBridge/Sync/OutboxUploader.swift",
    "HealthBridge/Sync/SyncCoordinator.swift",
    "HealthBridge/UI/OnboardingView.swift",
    "HealthBridge/UI/PairingView.swift",
    "HealthBridge/UI/SyncStatusView.swift",
    "HealthBridgeTests/HealthDataCatalogTests.swift",
    "HealthBridgeTests/HealthAuthorizationManagerTests.swift",
    "HealthBridgeTests/HealthPayloadMapperTests.swift",
    "HealthBridgeTests/FileOutboxStoreTests.swift",
    "HealthBridgeTests/HealthServerClientTests.swift",
    "HealthBridgeTests/OutboxUploaderTests.swift",
    "HealthBridgeTests/PairingSecurityTests.swift",
    "HealthBridgeTests/SyncCoordinatorTests.swift",
    "HealthBridgeUITests/HealthBridgeUITests.swift",
    "README.md",
)

CLOUD_OR_ANALYTICS_TOKENS = (
    "Firebase",
    "Sentry",
    "Amplitude",
    "Mixpanel",
    "TelemetryDeck",
    "AppCenter",
    "CloudKit",
    "GoogleAnalytics",
    "Datadog",
    "NewRelic",
    "AWSCore",
)

DEFERRED_TYPE_PATTERNS = (
    re.compile(r"\bHKClinicalTypeIdentifier\b"),
    re.compile(r"\bHKClinicalRecord\b"),
    re.compile(r"\bHKFHIRResource\b"),
    re.compile(r"\bHKMedication\w*\b"),
    re.compile(r"\bHKDocumentTypeIdentifier\b"),
    re.compile(r"\bHKCorrelationTypeIdentifier\b"),
    re.compile(r"\bHKCharacteristicTypeIdentifier\b"),
    re.compile(r"\bHKDataTypeIdentifier\b"),
    re.compile(r"\bHKElectrocardiogram\w*\b"),
    re.compile(r"\.\s*electrocardiogram(?:Type)?\b"),
    re.compile(r"\.\s*bloodGlucose\b"),
    re.compile(r"\.\s*bloodPressure(?:Systolic|Diastolic)?\b"),
    re.compile(r"\bHKStateOfMind\b"),
    re.compile(r"\.\s*workoutRoute\b"),
    re.compile(r"\bHKWorkoutRoute\w*\b"),
)

PACKAGE_TOKENS = (
    "XCRemoteSwiftPackageReference",
    "XCLocalSwiftPackageReference",
    "packageProductDependencies",
    "packageReferences",
)

ALLOWED_APPLE_IMPORTS = {
    "CryptoKit",
    "Darwin",
    "Foundation",
    "HealthKit",
    "Network",
    "OSLog",
    "Security",
    "SwiftUI",
}

ALLOWED_EXPLICIT_FRAMEWORKS = {"HealthKit"}

CORE_QUANTITY_IDENTIFIERS = {
    "activeEnergyBurned",
    "appleExerciseTime",
    "appleStandTime",
    "bodyFatPercentage",
    "bodyMass",
    "bodyMassIndex",
    "distanceWalkingRunning",
    "heartRate",
    "heartRateVariabilitySDNN",
    "restingHeartRate",
    "stepCount",
    "vo2Max",
    "walkingHeartRateAverage",
}

CORE_RAW_IDENTIFIERS = {
    "HKCategoryTypeIdentifierSleepAnalysis",
    "HKQuantityTypeIdentifierActiveEnergyBurned",
    "HKQuantityTypeIdentifierAppleExerciseTime",
    "HKQuantityTypeIdentifierAppleStandTime",
    "HKQuantityTypeIdentifierBodyFatPercentage",
    "HKQuantityTypeIdentifierBodyMass",
    "HKQuantityTypeIdentifierBodyMassIndex",
    "HKQuantityTypeIdentifierDistanceWalkingRunning",
    "HKQuantityTypeIdentifierHeartRate",
    "HKQuantityTypeIdentifierHeartRateVariabilitySDNN",
    "HKQuantityTypeIdentifierRestingHeartRate",
    "HKQuantityTypeIdentifierStepCount",
    "HKQuantityTypeIdentifierVO2Max",
    "HKQuantityTypeIdentifierWalkingHeartRateAverage",
    "HKWorkoutTypeIdentifier",
}


def _is_production_file(path: Path) -> bool:
    if path.suffix.lower() in {".md", ".txt", ".py"}:
        return False
    if _is_test_path(path):
        return False
    return path.suffix in {".swift", ".plist", ".pbxproj", ".entitlements"}


def _is_test_path(path: Path) -> bool:
    for part in path.parts[:-1]:
        if part in {"Tests", "UITests"} or part.endswith(("Tests", "UITests")):
            return True
    name = path.name
    return name.startswith("test_") or name.endswith(("Tests.swift", "UITests.swift"))


def _strip_swift_comments(source: str) -> str:
    """Remove Swift comments while preserving quoted literals and line numbers."""
    output = []
    index = 0
    state = "code"
    while index < len(source):
        current = source[index]
        following = source[index + 1] if index + 1 < len(source) else ""
        if state == "code":
            if current == '"':
                state = "string"
                output.append(current)
            elif current == "/" and following == "/":
                state = "line_comment"
                output.extend("  ")
                index += 1
            elif current == "/" and following == "*":
                state = "block_comment"
                output.extend("  ")
                index += 1
            else:
                output.append(current)
        elif state == "string":
            output.append(current)
            if current == "\\" and following:
                output.append(following)
                index += 1
            elif current == '"':
                state = "code"
        elif state == "line_comment":
            if current == "\n":
                output.append(current)
                state = "code"
            else:
                output.append(" ")
        else:
            if current == "*" and following == "/":
                output.extend("  ")
                index += 1
                state = "code"
            elif current == "\n":
                output.append(current)
            else:
                output.append(" ")
        index += 1
    return "".join(output)


def _mask_string_literals(source: str) -> str:
    return re.sub(r'"(?:\\.|[^"\\])*"', '""', source)


def _line_number(source: str, offset: int) -> int:
    return source.count("\n", 0, offset) + 1


def _is_local_host(host: str) -> bool:
    normalized = host.rstrip(".").lower()
    if normalized in {"localhost"} or normalized.endswith((".local", ".ts.net")):
        return True
    address_text = normalized.split("%", 1)[0]
    try:
        address = ipaddress.ip_address(address_text)
    except ValueError:
        return False
    if address.version == 4:
        return address.is_loopback or address.is_private
    return address.is_loopback or address.is_private or address.is_link_local


def _is_local_url(value: str) -> bool:
    try:
        parsed = urlsplit(value)
        port = parsed.port
    except ValueError:
        return False
    if parsed.scheme not in {"http", "https"} or not parsed.hostname:
        return False
    if parsed.username is not None or parsed.password is not None or parsed.fragment:
        return False
    if port is not None and not 1 <= port <= 65535:
        return False
    return _is_local_host(parsed.hostname)


def _finding(path: Path, root: Path, line: int, message: str) -> str:
    try:
        display = path.relative_to(root)
    except ValueError:
        display = path
    return f"{display}:{line}: {message}"


def _health_store_receivers(code: str) -> set[str]:
    receivers = set(
        re.findall(r"\b([A-Za-z_][A-Za-z0-9_]*)\s*:\s*HKHealthStore\b", code)
    )
    receivers.update(
        re.findall(
            r"\b(?:let|var)\s+([A-Za-z_][A-Za-z0-9_]*)"
            r"(?:\s*:\s*HKHealthStore)?\s*=\s*HKHealthStore\s*\(",
            code,
        )
    )
    assignment_pattern = re.compile(
        r"(?:\b(?:let|var)\s+)?(?:self\.)?([A-Za-z_][A-Za-z0-9_]*)\s*="
        r"\s*(?:self\.)?([A-Za-z_][A-Za-z0-9_]*)\b"
    )
    changed = True
    while changed:
        changed = False
        for target, source in assignment_pattern.findall(code):
            if source in receivers and target not in receivers:
                receivers.add(target)
                changed = True
    return receivers


def scan_forbidden(root: Path) -> list[str]:
    """Return privacy/scope violations found in production iOS declarations."""
    findings: list[str] = []
    for path in sorted(root.rglob("*")):
        if not path.is_file() or not _is_production_file(path.relative_to(root)):
            continue
        source = path.read_text(encoding="utf-8", errors="replace")
        uncommented = _strip_swift_comments(source) if path.suffix == ".swift" else source
        code = _mask_string_literals(uncommented) if path.suffix == ".swift" else uncommented

        if path.suffix == ".swift":
            for match in re.finditer(
                r"^\s*(?:@[A-Za-z_][A-Za-z0-9_]*(?:\([^)]*\))?\s+)*"
                r"import\s+(?:class\s+|struct\s+|enum\s+|protocol\s+|func\s+|var\s+|typealias\s+)?"
                r"([A-Za-z_][A-Za-z0-9_]*)",
                code,
                re.MULTILINE,
            ):
                if match.group(1) not in ALLOWED_APPLE_IMPORTS:
                    findings.append(
                        _finding(
                            path,
                            root,
                            _line_number(code, match.start()),
                            "unknown production framework import",
                        )
                    )

        for match in re.finditer(r"\bNSHealthUpdateUsageDescription\b", code):
            findings.append(
                _finding(path, root, _line_number(code, match.start()), "HealthKit update usage description")
            )

        mutation_patterns = (
            re.compile(r"\bHKHealthStore\s*\.\s*(?:save|delete|deleteObjects)\s*\("),
            re.compile(r"\bHKHealthStore\s*\([^)]*\)\s*\.\s*(?:save|delete|deleteObjects)\s*\("),
            re.compile(r"\b(?:healthStore|hkHealthStore)\s*\.\s*(?:save|delete|deleteObjects)\s*\("),
        )
        for pattern in mutation_patterns:
            for match in pattern.finditer(code):
                findings.append(
                    _finding(path, root, _line_number(code, match.start()), "HealthKit mutation call")
                )

        health_store_receivers = _health_store_receivers(code)
        for match in re.finditer(
            r"\b(?:self\.)?([A-Za-z_][A-Za-z0-9_]*)\s*\.\s*(?:save|delete|deleteObjects)\s*\(",
            code,
        ):
            if match.group(1) in health_store_receivers:
                findings.append(
                    _finding(path, root, _line_number(code, match.start()), "HealthKit mutation call")
                )

        for match in re.finditer(r"requestAuthorization\s*\(\s*toShare\s*:\s*", code):
            argument_source = code[match.end() :]
            explicitly_empty = bool(
                re.match(
                    r"(?:\[\s*\]|Set\s*<\s*HK(?:Sample|Object)Type\s*>\s*\(\s*\))",
                    argument_source,
                )
            )
            if not explicitly_empty:
                findings.append(
                    _finding(
                        path,
                        root,
                        _line_number(code, match.start()),
                        "non-empty HealthKit share authorization",
                    )
                )

        for identifier_kind, allowed in (
            ("HKQuantityTypeIdentifier", CORE_QUANTITY_IDENTIFIERS),
            ("HKCategoryTypeIdentifier", {"sleepAnalysis"}),
        ):
            for match in re.finditer(
                r"\b" + identifier_kind + r"\s*\.\s*([A-Za-z0-9_]+)", code
            ):
                if match.group(1) in allowed:
                    continue
                findings.append(
                    _finding(
                        path,
                        root,
                        _line_number(code, match.start()),
                        "HealthKit identifier outside frozen core",
                    )
                )
        for identifier_kind, allowed in (
            ("quantityType", CORE_QUANTITY_IDENTIFIERS),
            ("categoryType", {"sleepAnalysis"}),
        ):
            for match in re.finditer(
                r"\bHKObjectType\." + identifier_kind
                + r"\s*\(\s*forIdentifier\s*:\s*\.\s*([A-Za-z0-9_]+)",
                code,
            ):
                if match.group(1) not in allowed:
                    findings.append(
                        _finding(
                            path,
                            root,
                            _line_number(code, match.start()),
                            "HealthKit identifier outside frozen core",
                        )
                    )
        for pattern in DEFERRED_TYPE_PATTERNS:
            for match in pattern.finditer(code):
                findings.append(
                    _finding(
                        path,
                        root,
                        _line_number(code, match.start()),
                        "deferred HealthKit identifier",
                    )
                )

        if path.suffix == ".swift":
            for match in re.finditer(r'"(HK[A-Za-z0-9_]+)"', uncommented):
                identifier = match.group(1)
                is_health_identifier = identifier.startswith(
                    (
                        "HKCategoryTypeIdentifier",
                        "HKClinicalTypeIdentifier",
                        "HKCorrelationTypeIdentifier",
                        "HKDataTypeIdentifier",
                        "HKQuantityTypeIdentifier",
                        "HKWorkout",
                    )
                )
                if is_health_identifier and identifier not in CORE_RAW_IDENTIFIERS:
                    findings.append(
                        _finding(
                            path,
                            root,
                            _line_number(uncommented, match.start()),
                            "HealthKit identifier outside frozen core",
                        )
                    )

        for token in CLOUD_OR_ANALYTICS_TOKENS:
            for match in re.finditer(r"\b" + re.escape(token) + r"\w*\b", code):
                findings.append(
                    _finding(path, root, _line_number(code, match.start()), "cloud or analytics SDK")
                )
        for match in re.finditer(
            r"\b[A-Za-z_][A-Za-z0-9_]*(?:Analytics|Telemetry|Crashlytics|CloudSDK)[A-Za-z0-9_]*\b",
            code,
        ):
            findings.append(
                _finding(path, root, _line_number(code, match.start()), "cloud or analytics SDK")
            )

        if path.suffix == ".pbxproj":
            for token in PACKAGE_TOKENS:
                for match in re.finditer(re.escape(token), source):
                    findings.append(
                        _finding(
                            path,
                            root,
                            _line_number(source, match.start()),
                            "third-party package dependency",
                        )
                    )
            for match in re.finditer(
                r"(?:name|path)\s*=\s*(?:System/Library/Frameworks/)?([A-Za-z0-9_]+)\.framework\s*;",
                source,
            ):
                if match.group(1) not in ALLOWED_EXPLICIT_FRAMEWORKS:
                    findings.append(
                        _finding(
                            path,
                            root,
                            _line_number(source, match.start()),
                            "unknown explicit framework dependency",
                        )
                    )

        if path.suffix == ".swift":
            for match in re.finditer(r'"(https?://(?:\\.|[^"\\])+)"', uncommented):
                value = match.group(1)
                candidate = re.sub(r"\\\([^)]*\)", "x", value)
                if not _is_local_url(candidate):
                    findings.append(
                        _finding(
                            path,
                            root,
                            _line_number(uncommented, match.start()),
                            "non-local hard-coded origin",
                        )
                    )

    for package_file in ("Package.swift", "Package.resolved"):
        for path in root.rglob(package_file):
            if not _is_test_path(path.relative_to(root)):
                findings.append(_finding(path, root, 1, "third-party package dependency"))
    return sorted(set(findings))


def verify_deliverables(root: Path) -> list[str]:
    findings = [f"missing required deliverable: {relative}" for relative in REQUIRED_FILES if not (root / relative).is_file()]

    project = root / "HealthBridge.xcodeproj" / "project.pbxproj"
    if project.is_file():
        text = project.read_text(encoding="utf-8")
        targets = re.findall(r"IPHONEOS_DEPLOYMENT_TARGET\s*=\s*([^;]+);", text)
        if not targets or any(target.strip() != "17.0" for target in targets):
            findings.append("project minimum deployment target is not iOS 17.0")

    authorization = root / "HealthBridge" / "HealthKit" / "HealthAuthorizationManager.swift"
    adapter = root / "HealthBridge" / "HealthKit" / "HealthStoreAdapter.swift"
    if authorization.is_file() and adapter.is_file():
        manager_code = _strip_swift_comments(authorization.read_text(encoding="utf-8"))
        adapter_code = _strip_swift_comments(adapter.read_text(encoding="utf-8"))
        if not re.search(r"\.requestReadAuthorization\s*\(\s*readTypes\s*:", manager_code):
            findings.append("authorization manager does not use the read-only authorization API")
        if not re.search(
            r"healthStore\.requestAuthorization\s*\(\s*toShare\s*:\s*"
            r"(?:\[\s*\]|Set\s*<\s*HKSampleType\s*>\s*\(\s*\))\s*,\s*read\s*:\s*readTypes",
            adapter_code,
        ):
            findings.append("HealthKit adapter does not prove a literal empty share set")
        if re.search(r"func\s+requestAuthorization\s*\(", adapter_code):
            findings.append("HealthKit adapter exposes a share-capable authorization API")

    catalog = root / "HealthBridge" / "HealthKit" / "HealthDataCatalog.swift"
    if catalog.is_file():
        catalog_code = _strip_swift_comments(catalog.read_text(encoding="utf-8"))
        quantity_block = re.search(
            r"static\s+let\s+quantityMetrics\s*:\s*"
            r"\[\s*HKQuantityTypeIdentifier\s*:\s*MetricDefinition\s*\]\s*=\s*"
            r"\[(.*?)\n\s*\]",
            catalog_code,
            re.DOTALL,
        )
        declared = (
            set(re.findall(r"^\s*\.([A-Za-z0-9_]+)\s*:", quantity_block.group(1), re.MULTILINE))
            if quantity_block
            else set()
        )
        if declared != CORE_QUANTITY_IDENTIFIERS:
            findings.append("HealthKit quantity catalog differs from the frozen core allowlist")

    protected_store = root / "HealthBridge" / "Persistence" / "ProtectedFileStore.swift"
    if protected_store.is_file():
        text = _strip_swift_comments(protected_store.read_text(encoding="utf-8"))
        if ".protectionKey: FileProtectionType.complete" not in text:
            findings.append("protected persistence does not use complete file protection")
        if "isExcludedFromBackup = true" not in text:
            findings.append("protected persistence is not excluded from backup")

    app_model = root / "HealthBridge" / "App" / "AppModel.swift"
    pairing_store = root / "HealthBridge" / "Persistence" / "PairingStore.swift"
    if app_model.is_file():
        text = _strip_swift_comments(app_model.read_text(encoding="utf-8"))
        if not re.search(r"LocalServerURLValidator\.validate\s*\(\s*serverURL\s*\)", text):
            findings.append("user-entered server URL bypasses LocalServerURLValidator")
    if pairing_store.is_file():
        text = _strip_swift_comments(pairing_store.read_text(encoding="utf-8"))
        if len(re.findall(r"LocalServerURLValidator\.validate\s*\(", text)) < 2:
            findings.append("persisted server URL bypasses LocalServerURLValidator")

    client = root / "HealthBridge" / "Sync" / "HealthServerClient.swift"
    if client.is_file():
        text = _strip_swift_comments(client.read_text(encoding="utf-8"))
        ingest_constant = re.search(
            r"static\s+let\s+ingestTarget\s*=\s*\"/api/v1/mobile/ingest-batch\"",
            text,
        )
        upload_pair = re.search(
            r"func\s+upload\b.{0,2500}?signedRequest\s*\(\s*"
            r"method\s*:\s*\"POST\"\s*,\s*target\s*:\s*Self\.ingestTarget\b",
            text,
            re.DOTALL,
        )
        if not ingest_constant or not upload_pair:
            findings.append("health-server upload is not POST to the exact ingest endpoint")

        status_constant = re.search(
            r"static\s+let\s+syncStatusPath\s*=\s*\"/api/v1/mobile/sync-status\"",
            text,
        )
        status_pair = re.search(
            r"func\s+fetchSyncStatus\b.{0,3000}?signedRequest\s*\(\s*"
            r"method\s*:\s*\"GET\"\s*,\s*target\s*:\s*target\b",
            text,
            re.DOTALL,
        )
        target_uses_status_path = re.search(
            r"let\s+target\s*=\s*\"\\\(Self\.syncStatusPath\)\?device_id=",
            text,
        )
        if not status_constant or not status_pair or not target_uses_status_path:
            findings.append("health-server status is not GET from the exact sync-status endpoint")
    return findings


def main() -> int:
    findings = scan_forbidden(APP_ROOT) + verify_deliverables(APP_ROOT)
    for relative in (
        "docs/p5_acceptance_checklist.md",
        "scripts/test_p5_acceptance.py",
    ):
        if not (ROOT / relative).is_file():
            findings.append(f"missing required P5 acceptance deliverable: {relative}")
    if findings:
        print("P5 acceptance failed:", file=sys.stderr)
        for finding in findings:
            print(f"- {finding}", file=sys.stderr)
        return 1
    print("P5 static acceptance passed")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
