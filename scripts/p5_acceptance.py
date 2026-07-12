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
    "HealthBridge/Persistence/FileOutboxStore.swift",
    "HealthBridge/Persistence/HealthStateStore.swift",
    "HealthBridge/Persistence/KeychainSecretStore.swift",
    "HealthBridge/Sync/HealthServerClient.swift",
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

DEFERRED_RAW_IDENTIFIER_PATTERNS = (
    re.compile(r"^HKClinicalTypeIdentifier"),
    re.compile(r"^HKDataTypeIdentifier(?:Medication|Electrocardiogram)"),
    re.compile(r"^HKQuantityTypeIdentifierBlood(?:Glucose|Pressure)"),
    re.compile(r"^HKCorrelationTypeIdentifierBloodPressure$"),
    re.compile(r"^HKWorkoutRouteTypeIdentifier$"),
)

PACKAGE_TOKENS = (
    "XCRemoteSwiftPackageReference",
    "XCLocalSwiftPackageReference",
    "packageProductDependencies",
    "packageReferences",
)


def _is_production_file(path: Path) -> bool:
    if path.suffix.lower() in {".md", ".txt", ".py"}:
        return False
    if any("test" in part.lower() for part in path.parts):
        return False
    return path.suffix in {".swift", ".plist", ".pbxproj", ".entitlements"}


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


def scan_forbidden(root: Path) -> list[str]:
    """Return privacy/scope violations found in production iOS declarations."""
    findings: list[str] = []
    for path in sorted(root.rglob("*")):
        if not path.is_file() or not _is_production_file(path.relative_to(root)):
            continue
        source = path.read_text(encoding="utf-8", errors="replace")
        uncommented = _strip_swift_comments(source) if path.suffix == ".swift" else source
        code = _mask_string_literals(uncommented) if path.suffix == ".swift" else uncommented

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

        for match in re.finditer(r"requestAuthorization\s*\(\s*toShare\s*:\s*", code):
            argument_source = code[match.end() :]
            explicitly_empty = bool(
                re.match(
                    r"(?:\[\s*\]|Set\s*<\s*HK(?:Sample|Object)Type\s*>\s*\(\s*\))",
                    argument_source,
                )
            )
            argument_match = re.match(r"([A-Za-z_][A-Za-z0-9_]*)", argument_source)
            argument = argument_match.group(1) if argument_match else ""
            is_known_adapter_forward = (
                path.name == "HealthStoreAdapter.swift" and argument == "shareTypes"
            )
            if not explicitly_empty and not is_known_adapter_forward:
                findings.append(
                    _finding(
                        path,
                        root,
                        _line_number(code, match.start()),
                        "non-empty HealthKit share authorization",
                    )
                )

        for match in re.finditer(r"\bHKCategoryTypeIdentifier\s*\.\s*([A-Za-z0-9_]+)", code):
            if match.group(1) != "sleepAnalysis":
                findings.append(
                    _finding(
                        path,
                        root,
                        _line_number(code, match.start()),
                        "deferred HealthKit identifier",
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
                is_deferred_category = (
                    identifier.startswith("HKCategoryTypeIdentifier")
                    and identifier != "HKCategoryTypeIdentifierSleepAnalysis"
                )
                if is_deferred_category or any(
                    pattern.search(identifier) for pattern in DEFERRED_RAW_IDENTIFIER_PATTERNS
                ):
                    findings.append(
                        _finding(
                            path,
                            root,
                            _line_number(uncommented, match.start()),
                            "deferred HealthKit identifier",
                        )
                    )

        for token in CLOUD_OR_ANALYTICS_TOKENS:
            for match in re.finditer(r"\b" + re.escape(token) + r"\w*\b", code):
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

        if path.suffix == ".swift":
            for match in re.finditer(r'"(https?://(?:\\.|[^"\\])+)"', uncommented):
                value = match.group(1)
                if "\\(" in value:
                    continue
                if not _is_local_url(value):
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
            if not any("test" in part.lower() for part in path.parts):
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
    if authorization.is_file():
        text = _mask_string_literals(_strip_swift_comments(authorization.read_text(encoding="utf-8")))
        if not re.search(r"toShare\s*:\s*Set<HKSampleType>\s*\(\s*\)", text):
            findings.append("authorization manager does not prove an empty share set")

    protected_store = root / "HealthBridge" / "Persistence" / "ProtectedFileStore.swift"
    if protected_store.is_file():
        text = protected_store.read_text(encoding="utf-8")
        if ".protectionKey: FileProtectionType.complete" not in text:
            findings.append("protected persistence does not use complete file protection")
        if "isExcludedFromBackup = true" not in text:
            findings.append("protected persistence is not excluded from backup")

    client = root / "HealthBridge" / "Sync" / "HealthServerClient.swift"
    if client.is_file():
        text = client.read_text(encoding="utf-8")
        for endpoint in (
            '"/api/v1/mobile/ingest-batch"',
            '"/api/v1/mobile/sync-status"',
        ):
            if endpoint not in text:
                findings.append(f"health-server client missing exact endpoint {endpoint}")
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
