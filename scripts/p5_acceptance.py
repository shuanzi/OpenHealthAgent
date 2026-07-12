#!/usr/bin/env python3
"""Static P5 iOS HealthBridge acceptance checks.

The executable Xcode tests remain the behavioral gate.  This scanner protects
the frozen privacy boundary and verifies that the expected P5 deliverables are
present without treating tests, comments, or documentation as production code.
"""

from __future__ import annotations

import ipaddress
import plistlib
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

ALLOWED_EXPLICIT_FRAMEWORKS = {
    "CryptoKit",
    "Foundation",
    "HealthKit",
    "Network",
    "OSLog",
    "Security",
    "SwiftUI",
    "XCTest",
}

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

CORE_IDENTIFIER_SYMBOLS = {
    "HKQuantityTypeIdentifier": CORE_QUANTITY_IDENTIFIERS,
    "HKCategoryTypeIdentifier": {"sleepAnalysis"},
}


def _identifier_argument_is_allowlisted(kind: str, argument: str) -> bool:
    type_name = "HKQuantityTypeIdentifier" if kind == "quantityType" else "HKCategoryTypeIdentifier"
    allowed = CORE_IDENTIFIER_SYMBOLS.get(type_name, set())
    value = argument.strip()
    shorthand = re.fullmatch(r"\.([A-Za-z_][A-Za-z0-9_]*)", value)
    if shorthand:
        return shorthand.group(1) in allowed
    qualified = re.fullmatch(
        re.escape(type_name) + r"\.([A-Za-z_][A-Za-z0-9_]*)", value
    )
    if qualified:
        return qualified.group(1) in allowed
    literal_raw = re.match(
        re.escape(type_name) + r"\s*\(\s*rawValue\s*:\s*\"([^\"]+)\"", value
    )
    return bool(literal_raw and literal_raw.group(1) in CORE_RAW_IDENTIFIERS)


def _is_production_file(path: Path, *, fixture_root: bool) -> bool:
    if path.suffix.lower() in {".md", ".txt", ".py"}:
        return False
    if _is_test_path(path, fixture_root=fixture_root):
        return False
    return path.suffix in {".swift", ".plist", ".pbxproj", ".entitlements"}


def _is_test_path(path: Path, *, fixture_root: bool) -> bool:
    directories = path.parts[:-1]
    if directories and directories[0] in {"HealthBridgeTests", "HealthBridgeUITests"}:
        return True
    return fixture_root and any(part in {"Tests", "UITests"} for part in directories)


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
    normalized = host.lower()
    if normalized == "localhost":
        return True
    if all(character.isdigit() or character == "." for character in normalized):
        parts = normalized.split(".")
        if len(parts) != 4:
            return False
        octets = []
        for part in parts:
            if not part or (len(part) > 1 and part.startswith("0")):
                return False
            try:
                value = int(part)
            except ValueError:
                return False
            if not 0 <= value <= 255:
                return False
            octets.append(value)
        return (
            octets[0] in {10, 127}
            or (octets[0] == 172 and 16 <= octets[1] <= 31)
            or (octets[0] == 192 and octets[1] == 168)
        )

    address_text, marker, encoded_zone = normalized.partition("%")
    try:
        address = ipaddress.ip_address(address_text)
    except ValueError:
        labels = normalized.split(".")
        if len(labels) <= 1 or not normalized.endswith((".local", ".ts.net")):
            return False
        return all(
            label
            and len(label) <= 63
            and label[0].isalnum()
            and label[-1].isalnum()
            and all(character.isalnum() or character == "-" for character in label)
            for label in labels
        )
    if address.version != 6:
        return False
    is_loopback = address == ipaddress.IPv6Address("::1")
    is_unique_local = address in ipaddress.IPv6Network("fc00::/7")
    is_link_local = address in ipaddress.IPv6Network("fe80::/10")
    if marker:
        zone = encoded_zone[2:] if encoded_zone.startswith("25") else ""
        if not zone or not re.fullmatch(r"[A-Za-z0-9._-]+", zone):
            return False
        return is_link_local
    return is_loopback or is_unique_local or is_link_local


def _is_local_url(value: str) -> bool:
    if value != value.strip():
        return False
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
    if parsed.hostname.lower().endswith(".ts.net") and parsed.scheme != "https":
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


def _split_swift_concatenation(expression: str) -> list[str]:
    parts = []
    start = 0
    in_string = False
    escaped = False
    interpolation_depth = 0
    for index, character in enumerate(expression):
        if in_string:
            if escaped:
                escaped = False
                if character == "(":
                    interpolation_depth = 1
                continue
            if character == "\\":
                escaped = True
                continue
            if interpolation_depth:
                if character == "(":
                    interpolation_depth += 1
                elif character == ")":
                    interpolation_depth -= 1
                continue
            if character == '"':
                in_string = False
            continue
        if character == '"':
            in_string = True
        elif character == "+":
            parts.append(expression[start:index].strip())
            start = index + 1
    parts.append(expression[start:].strip().rstrip(";"))
    return parts


def _evaluate_swift_string_expression(
    expression: str, constants: dict[str, str]
) -> str | None:
    values = []
    for part in _split_swift_concatenation(expression):
        if re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", part):
            values.append(constants.get(part, "dynamic.invalid"))
            continue
        literal = re.fullmatch(r'"((?:\\.|[^"\\])*)"', part)
        if not literal:
            return None
        content = literal.group(1)

        def replace_interpolation(match: re.Match[str]) -> str:
            name = match.group(1).strip()
            if re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", name):
                return constants.get(name, "dynamic.invalid")
            return "dynamic.invalid"

        content = re.sub(r"\\\(([^)]*)\)", replace_interpolation, content)
        values.append(content.replace(r"\"", '"').replace(r"\\", "\\"))
    return "".join(values)


def _swift_statements(source: str) -> list[tuple[int, int, str]]:
    physical = []
    buffer = []
    line = 1
    start_line = 1
    in_string = False
    escaped = False
    for character in source:
        if in_string:
            buffer.append(character)
            if escaped:
                escaped = False
            elif character == "\\":
                escaped = True
            elif character == '"':
                in_string = False
            if character == "\n":
                line += 1
            continue
        if character == '"':
            in_string = True
            buffer.append(character)
        elif character in {";", "\n"}:
            physical.append((start_line, line, "".join(buffer).strip(), character))
            buffer = []
            if character == "\n":
                line += 1
            start_line = line
        else:
            buffer.append(character)
    physical.append((start_line, line, "".join(buffer).strip(), "eof"))

    statements: list[tuple[int, int, str]] = []
    current: tuple[int, int, str, str] | None = None
    for start, end, text, boundary in physical:
        if not text:
            if current and boundary == ";":
                statements.append((current[0], current[1], current[2]))
                current = None
            continue
        if current is None:
            current = (start, end, text, boundary)
            continue
        should_continue = current[3] == "\n" and (
            current[2].rstrip().endswith(("=", "+")) or text.lstrip().startswith("+")
        )
        if should_continue:
            current = (current[0], end, current[2] + " " + text, boundary)
        else:
            statements.append((current[0], current[1], current[2]))
            current = (start, end, text, boundary)
    if current:
        statements.append((current[0], current[1], current[2]))
    return statements


def _swift_string_constants(
    source: str,
) -> tuple[list[tuple[int, str]], set[int], set[int]]:
    bindings = []
    pattern = re.compile(
        r"\s*(?:(?:private|fileprivate|internal|public|static|class|final)\s+)*"
        r"(?:let|var)\s+([A-Za-z_][A-Za-z0-9_]*)"
        r"(?:\s*:\s*String)?\s*=\s*(.+?)\s*"
    )
    for start, end, statement in _swift_statements(source):
        match = pattern.fullmatch(statement)
        if match:
            bindings.append((match.group(1), match.group(2), start, end))

    constants: dict[str, str] = {}
    for _ in range(max(1, len(bindings))):
        changed = False
        for name, expression, _, _ in bindings:
            value = _evaluate_swift_string_expression(expression, constants)
            if value is None:
                continue
            if constants.get(name) != value:
                constants[name] = value
                changed = True
        if not changed:
            break
    results: list[tuple[int, str]] = []
    binding_lines: set[int] = set()
    unresolved_lines: set[int] = set()
    for _, expression, start, end in bindings:
        value = _evaluate_swift_string_expression(expression, constants)
        if value is None:
            continue
        binding_lines.update(range(start, end + 1))
        if value.startswith(("http://", "https://")):
            results.append((start, value))
        elif "://" in value or "://" in expression:
            unresolved_lines.add(start)
    return sorted(set(results)), binding_lines, unresolved_lines


def scan_forbidden(root: Path) -> list[str]:
    """Return privacy/scope violations found in production iOS declarations."""
    findings: list[str] = []
    fixture_root = root.resolve() != APP_ROOT.resolve()
    for path in sorted(root.rglob("*")):
        if not path.is_file() or not _is_production_file(
            path.relative_to(root), fixture_root=fixture_root
        ):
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
        for match in re.finditer(
            r"\b(HK(?:Quantity|Category|Clinical|Correlation|Characteristic|Data)TypeIdentifier)"
            r"\s*\(\s*rawValue\s*:\s*([^\)]+)\)",
            uncommented,
        ):
            type_name = match.group(1)
            argument = match.group(2).strip()
            literal = re.fullmatch(r'"([^"\\]+)"', argument)
            if not literal:
                message = "HealthKit identifier cannot be proven allowlisted"
            else:
                kind = {
                    "HKQuantityTypeIdentifier": "quantityType",
                    "HKCategoryTypeIdentifier": "categoryType",
                }.get(type_name)
                literal_expression = (
                    f'{type_name}(rawValue: "{literal.group(1)}")'
                )
                if kind and _identifier_argument_is_allowlisted(kind, literal_expression):
                    continue
                message = "HealthKit identifier outside frozen core"
            findings.append(
                _finding(path, root, _line_number(uncommented, match.start()), message)
            )

        for match in re.finditer(
            r"\b(?:let|var)\s+[A-Za-z_][A-Za-z0-9_]*\s*:\s*"
            r"(HK(?:Quantity|Category|Clinical|Correlation|Characteristic|Data)TypeIdentifier)"
            r"\s*=\s*\.\s*([A-Za-z_][A-Za-z0-9_]*)",
            code,
        ):
            allowed = CORE_IDENTIFIER_SYMBOLS.get(match.group(1), set())
            if match.group(2) not in allowed:
                findings.append(
                    _finding(
                        path,
                        root,
                        _line_number(code, match.start()),
                        "HealthKit identifier outside frozen core",
                    )
                )

        for match in re.finditer(
            r"\bHKObjectType\.(quantityType|categoryType|clinicalType|correlationType|characteristicType)"
            r"\s*\(\s*forIdentifier\s*:\s*([^\)][^\)]*?)\)",
            uncommented,
        ):
            if match.group(1) in {"quantityType", "categoryType"} and _identifier_argument_is_allowlisted(
                match.group(1), match.group(2)
            ):
                continue
            findings.append(
                _finding(
                    path,
                    root,
                    _line_number(uncommented, match.start()),
                    "HealthKit identifier cannot be proven allowlisted",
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
            for match in re.finditer(
                r"(?:name|path)\s*=\s*[^;\n]*\.xcframework\s*;", source
            ):
                findings.append(
                    _finding(
                        path,
                        root,
                        _line_number(source, match.start()),
                        "xcframework dependency",
                    )
                )
            for match in re.finditer(
                r"(?:name|path)\s*=\s*[^;\n]*\.a\s*;", source
            ):
                findings.append(
                    _finding(
                        path,
                        root,
                        _line_number(source, match.start()),
                        "static library dependency",
                    )
                )
            for match in re.finditer(r"(?<![A-Za-z0-9_])-l[A-Za-z0-9_+.-]+", source):
                findings.append(
                    _finding(
                        path,
                        root,
                        _line_number(source, match.start()),
                        "linker library dependency",
                    )
                )
            for match in re.finditer(
                r"(?<![A-Za-z0-9_])-framework\s+([A-Za-z0-9_]+)", source
            ):
                if match.group(1) not in ALLOWED_EXPLICIT_FRAMEWORKS:
                    findings.append(
                        _finding(
                            path,
                            root,
                            _line_number(source, match.start()),
                            "unknown linker framework dependency",
                        )
                    )

        if path.suffix == ".swift":
            evaluated_urls, binding_lines, unresolved_url_lines = _swift_string_constants(
                uncommented
            )
            for match in re.finditer(r'"(https?://(?:\\.|[^"\\])+)"', uncommented):
                line = _line_number(uncommented, match.start())
                if line in binding_lines:
                    continue
                value = match.group(1)
                candidate = re.sub(r"\\\([^)]*\)", "x", value)
                if not _is_local_url(candidate):
                    findings.append(
                        _finding(
                            path,
                            root,
                            line,
                            "non-local hard-coded origin",
                        )
                    )
            for line, value in evaluated_urls:
                if not _is_local_url(value):
                    findings.append(
                        _finding(path, root, line, "non-local hard-coded origin")
                    )
            for line in unresolved_url_lines:
                findings.append(
                    _finding(path, root, line, "non-local hard-coded origin")
                )

    for package_file in ("Package.swift", "Package.resolved"):
        for path in root.rglob(package_file):
            if not _is_test_path(path.relative_to(root), fixture_root=fixture_root):
                findings.append(_finding(path, root, 1, "third-party package dependency"))
    return sorted(set(findings))


def verify_deliverables(root: Path) -> list[str]:
    findings = [f"missing required deliverable: {relative}" for relative in REQUIRED_FILES if not (root / relative).is_file()]

    info_plist = root / "HealthBridge" / "Info.plist"
    if info_plist.is_file():
        try:
            with info_plist.open("rb") as stream:
                plist = plistlib.load(stream)
        except (OSError, plistlib.InvalidFileException, ValueError, TypeError):
            findings.append("Info.plist is not a valid property list")
        else:
            ats = plist.get("NSAppTransportSecurity") if isinstance(plist, dict) else None
            if not isinstance(ats, dict) or ats.get("NSAllowsLocalNetworking") is not True:
                findings.append("Info.plist does not enable ATS local networking")
            if (
                isinstance(ats, dict)
                and "NSAllowsArbitraryLoads" in ats
                and ats["NSAllowsArbitraryLoads"] is not False
            ):
                findings.append("Info.plist enables arbitrary ATS loads")

    project = root / "HealthBridge.xcodeproj" / "project.pbxproj"
    if project.is_file():
        text = project.read_text(encoding="utf-8")
        targets = re.findall(r"IPHONEOS_DEPLOYMENT_TARGET\s*=\s*([^;]+);", text)
        if not targets or any(target.strip() != "17.0" for target in targets):
            findings.append("project minimum deployment target is not iOS 17.0")
        findings.extend(_production_test_source_membership_findings(root, text))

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


def _production_test_source_membership_findings(root: Path, project: str) -> list[str]:
    def closing_brace(opening: int) -> int | None:
        depth = 1
        index = opening + 1
        state = "code"
        while index < len(project):
            current = project[index]
            following = project[index + 1] if index + 1 < len(project) else ""
            if state == "code":
                if current == '"':
                    state = "string"
                elif current == "/" and following == "*":
                    state = "block_comment"
                    index += 1
                elif current == "/" and following == "/":
                    state = "line_comment"
                    index += 1
                elif current == "{":
                    depth += 1
                elif current == "}":
                    depth -= 1
                    if depth == 0:
                        return index
            elif state == "string":
                if current == "\\" and following:
                    index += 1
                elif current == '"':
                    state = "code"
            elif state == "block_comment":
                if current == "*" and following == "/":
                    state = "code"
                    index += 1
            elif current == "\n":
                state = "code"
            index += 1
        return None

    objects: dict[str, tuple[str, str]] = {}
    assignment_pattern = re.compile(
        r"^[ \t]*([A-Za-z0-9_]+)(?:[ \t]*/\*[^\n]*?\*/)?[ \t]*=[ \t]*\{",
        re.MULTILINE,
    )
    for match in assignment_pattern.finditer(project):
        opening = match.end() - 1
        closing = closing_brace(opening)
        if closing is None:
            continue
        body = project[opening + 1 : closing]
        isa_match = re.match(r"\s*isa\s*=\s*([A-Za-z0-9_]+)\s*;", body)
        if isa_match:
            objects[match.group(1)] = (isa_match.group(1), body[isa_match.end() :])

    production_targets = [
        body
        for isa, body in objects.values()
        if isa == "PBXNativeTarget"
        and re.search(r"\bname\s*=\s*HealthBridge\s*;", body)
        and 'productType = "com.apple.product-type.application";' in body
    ]
    if len(production_targets) != 1:
        return ["cannot verify production HealthBridge target membership"]
    production_target = production_targets[0]
    phases_match = re.search(r"buildPhases\s*=\s*\((.*?)\);", production_target, re.DOTALL)
    if phases_match is None:
        return ["cannot verify production HealthBridge Sources phase"]
    source_phase_ids = [
        identifier
        for identifier in re.findall(r"\b([A-Za-z0-9_]+)\b", phases_match.group(1))
        if objects.get(identifier, (None, None))[0] == "PBXSourcesBuildPhase"
    ]
    if len(source_phase_ids) != 1:
        return ["cannot verify production HealthBridge Sources phase"]
    source_phase_id = source_phase_ids[0]
    files_match = re.search(
        r"files\s*=\s*\((.*?)\);",
        objects[source_phase_id][1],
        re.DOTALL,
    )
    if files_match is None:
        return ["cannot verify production HealthBridge Sources phase"]

    project_objects = [
        body for isa, body in objects.values() if isa == "PBXProject"
    ]
    if len(project_objects) != 1:
        return ["cannot verify PBXProject mainGroup"]
    main_group_match = re.search(
        r"\bmainGroup\s*=\s*([A-Za-z0-9_]+)\b",
        project_objects[0],
    )
    if main_group_match is None:
        return ["cannot verify PBXProject mainGroup"]
    main_group_id = main_group_match.group(1)
    if objects.get(main_group_id, (None, None))[0] != "PBXGroup":
        return ["cannot verify PBXProject mainGroup"]

    parent_groups: dict[str, set[str]] = {}
    for group_id, (isa, body) in objects.items():
        if isa != "PBXGroup":
            continue
        children_match = re.search(r"children\s*=\s*\((.*?)\);", body, re.DOTALL)
        if children_match:
            for child_id in re.findall(r"\b([A-Za-z0-9_]+)\b\s*(?:/\*[^\n]*?\*/)?\s*,", children_match.group(1)):
                parent_groups.setdefault(child_id, set()).add(group_id)

    def setting(body: str, key: str) -> str | None:
        match = re.search(
            rf"\b{re.escape(key)}\s*=\s*(?:\"([^\"]*)\"|([^;\n]+))\s*;",
            body,
        )
        if match is None:
            return None
        return match.group(1) if match.group(1) is not None else match.group(2).strip()

    root_resolved = root.resolve()

    def within_root(path: Path) -> bool:
        try:
            path.relative_to(root_resolved)
            return True
        except ValueError:
            return False

    def append_component(base: Path, raw: str) -> tuple[Path | None, str | None]:
        component = Path(raw)
        if component.is_absolute() or ".." in component.parts:
            return None, "escapes project root"
        candidate = base / component
        if not within_root(candidate):
            return None, "escapes project root"
        return candidate, None

    def resolved_path(file_ref_id: str, body: str) -> tuple[Path | None, str | None]:
        chain: list[str] = []
        current = file_ref_id
        seen: set[str] = set()
        while current != main_group_id:
            if current in seen:
                return None, "group cycle"
            seen.add(current)
            parents = parent_groups.get(current, set())
            if not parents:
                return None, "missing parent group"
            if len(parents) != 1:
                return None, "ambiguous parent groups"
            parent_id = next(iter(parents))
            if objects.get(parent_id, (None, None))[0] != "PBXGroup":
                return None, "invalid parent group"
            chain.append(parent_id)
            current = parent_id
        if parent_groups.get(main_group_id):
            return None, "ambiguous mainGroup parent"

        base = root_resolved
        for group_id in reversed(chain):
            group_body = objects[group_id][1]
            source_tree = setting(group_body, "sourceTree")
            if source_tree not in {"<group>", "SOURCE_ROOT"}:
                return None, f"unsupported sourceTree {source_tree or 'missing'}"
            if source_tree == "SOURCE_ROOT":
                base = root_resolved
            group_path = setting(group_body, "path")
            if group_path:
                base, error = append_component(base, group_path)
                if error:
                    return None, error
                assert base is not None

        source_tree = setting(body, "sourceTree")
        if source_tree not in {"<group>", "SOURCE_ROOT"}:
            return None, f"unsupported sourceTree {source_tree or 'missing'}"
        raw_path = setting(body, "path")
        if raw_path is None or not raw_path:
            return None, "missing path"
        if source_tree == "SOURCE_ROOT":
            base = root_resolved
        candidate, error = append_component(base, raw_path)
        if error:
            return None, error
        assert candidate is not None
        if not candidate.exists() or not candidate.is_file():
            return None, "source file does not exist"
        try:
            resolved = candidate.resolve(strict=True)
        except (OSError, RuntimeError):
            return None, "source file cannot be resolved"
        if not within_root(resolved):
            return None, "escapes project root through symlink"
        return resolved.relative_to(root_resolved), None

    findings: list[str] = []
    for build_file_id in re.findall(
        r"\b([A-Za-z0-9_]+)\b\s*(?:/\*[^\n]*?\*/)?\s*,",
        files_match.group(1),
    ):
        build_object = objects.get(build_file_id)
        if build_object is None or build_object[0] != "PBXBuildFile":
            findings.append(
                f"cannot verify production source build-file {build_file_id}"
            )
            continue
        build_body = build_object[1]
        reference_match = re.search(r"\bfileRef\s*=\s*([A-Za-z0-9_]+)\b", build_body)
        if reference_match is None:
            findings.append(
                f"cannot verify production source build-file {build_file_id} file-reference"
            )
            continue
        reference_id = reference_match.group(1)
        reference_object = objects.get(reference_id)
        if reference_object is None or reference_object[0] != "PBXFileReference":
            findings.append(
                f"cannot verify production source file-reference {reference_id}"
            )
            continue
        reference_body = reference_object[1]
        path, path_error = resolved_path(reference_id, reference_body)
        if path_error:
            findings.append(
                f"cannot verify production source file-reference {reference_id} path: "
                f"{path_error}"
            )
            continue
        assert path is not None
        if path.suffix != ".swift":
            continue
        if any(
            part.casefold() in {"healthbridgetests", "healthbridgeuitests"}
            for part in path.parts
        ):
            findings.append(
                f"{path}: test-directory Swift belongs to production HealthBridge target"
            )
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
