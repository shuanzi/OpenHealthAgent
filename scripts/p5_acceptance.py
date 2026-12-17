#!/usr/bin/env python3
"""Static P5 iOS HealthBridge acceptance checks.

The executable Xcode tests remain the behavioral gate.  This scanner protects
the frozen privacy boundary and verifies that the expected P5 deliverables are
present without treating tests, comments, or documentation as production code.
"""

from __future__ import annotations

import ipaddress
import json
import plistlib
import re
import subprocess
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
    "AppIntents",
    "AVFoundation",
    "Combine",
    "CoreImage",
    "CryptoKit",
    "Darwin",
    "Foundation",
    "HealthKit",
    "Network",
    "OSLog",
    "Security",
    "SQLite3",
    "SwiftUI",
    "UIKit",
}

APPROVED_RELAY_IMPORT_FILES = {
    "HealthBridge/App/AppModel.swift": {"RelayPhone", "RelaySecurity"},
    "HealthBridge/Persistence/RelayPhoneController.swift": {"RelayPhone", "RelaySecurity"},
    "HealthBridge/HealthKit/HealthKitReader.swift": {"RelayPhone", "RelaySecurity"},
    "HealthBridge/UI/FamilyPairingView.swift": {"RelayPhone"},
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

POST_P6_OPTIONAL_QUANTITY_IDENTIFIERS = {
    "respiratoryRate",
    "appleSleepingWristTemperature",
    "oxygenSaturation",
    "appleWalkingSteadiness",
    "walkingSpeed",
    "workoutEffortScore",
    "dietaryCaffeine",
    "dietaryWater",
}

POST_P6_OPTIONAL_CATEGORY_IDENTIFIERS = {"mindfulSession"}

POST_P6_OPTIONAL_RAW_IDENTIFIERS = {
    "HKCategoryTypeIdentifierMindfulSession",
    "HKQuantityTypeIdentifierRespiratoryRate",
    "HKQuantityTypeIdentifierAppleSleepingWristTemperature",
    "HKQuantityTypeIdentifierOxygenSaturation",
    "HKQuantityTypeIdentifierAppleWalkingSteadiness",
    "HKQuantityTypeIdentifierWalkingSpeed",
    "HKQuantityTypeIdentifierWorkoutEffortScore",
    "HKQuantityTypeIdentifierDietaryCaffeine",
    "HKQuantityTypeIdentifierDietaryWater",
}

ALLOWED_QUANTITY_IDENTIFIERS = CORE_QUANTITY_IDENTIFIERS | POST_P6_OPTIONAL_QUANTITY_IDENTIFIERS
ALLOWED_CATEGORY_IDENTIFIERS = {"sleepAnalysis"} | POST_P6_OPTIONAL_CATEGORY_IDENTIFIERS
ALLOWED_RAW_IDENTIFIERS = CORE_RAW_IDENTIFIERS | POST_P6_OPTIONAL_RAW_IDENTIFIERS
ALLOWED_IDENTIFIER_SYMBOLS = {
    "HKQuantityTypeIdentifier": ALLOWED_QUANTITY_IDENTIFIERS,
    "HKCategoryTypeIdentifier": ALLOWED_CATEGORY_IDENTIFIERS,
}


def _identifier_argument_is_allowlisted(kind: str, argument: str) -> bool:
    type_name = "HKQuantityTypeIdentifier" if kind == "quantityType" else "HKCategoryTypeIdentifier"
    allowed = ALLOWED_IDENTIFIER_SYMBOLS.get(type_name, set())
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
    return bool(literal_raw and literal_raw.group(1) in ALLOWED_RAW_IDENTIFIERS)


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


def _mask_swift_code(source: str) -> str:
    """Mask comments and Swift strings without changing offsets or newlines."""
    strings = re.compile(r'(#+)?("""|")')

    def skip_comment(index):
        if source.startswith("//", index):
            end = source.find("\n", index)
            return len(source) if end < 0 else end
        if not source.startswith("/*", index):
            return None
        index, depth = index + 2, 1
        while index < len(source) and depth:
            if source.startswith("/*", index):
                depth += 1
                index += 2
            elif source.startswith("*/", index):
                depth -= 1
                index += 2
            else:
                index += 1
        return index

    def skip_interpolation(index):
        depth = 1
        while index < len(source) and depth:
            comment = skip_comment(index)
            string = strings.match(source, index)
            if comment is not None:
                index = comment
            elif string:
                index = skip_string(string)
            else:
                if source[index] == "(":
                    depth += 1
                elif source[index] == ")":
                    depth -= 1
                index += 1
        return index

    def skip_string(string):
        hashes, quote = string.group(1) or "", string.group(2)
        index = string.end()
        while index < len(source):
            if source.startswith("\\" + hashes + "(", index):
                index = skip_interpolation(index + len(hashes) + 2)
            elif source.startswith("\\" + hashes, index):
                index = min(len(source), index + len(hashes) + 2)
            elif source.startswith(quote + hashes, index):
                return index + len(quote + hashes)
            else:
                index += 1
        return index

    output, index = list(source), 0
    while index < len(source):
        start = index
        comment = skip_comment(index)
        string = strings.match(source, index)
        if comment is not None:
            index = comment
        elif string:
            index = skip_string(string)
        else:
            index += 1
            continue
        output[start:index] = [char if char in "\r\n" else " " for char in source[start:index]]
    return "".join(output)


def _extract_balanced(masked: str, open_index: int, open_ch: str, close_ch: str) -> int | None:
    pairs = {"(": ")", "[": "]", "{": "}"}
    if not 0 <= open_index < len(masked) or masked[open_index] != open_ch or pairs.get(open_ch) != close_ch:
        return None
    stack = []
    for index in range(open_index, len(masked)):
        char = masked[index]
        if char in pairs:
            stack.append(pairs[char])
        elif char in pairs.values():
            if not stack or stack.pop() != char:
                return None
            if not stack:
                return index
    return None


def _top_level_separators(masked: str, separator: str) -> list[int] | None:
    positions, index = [], 0
    while index < len(masked):
        char = masked[index]
        if char in "([{":
            end = _extract_balanced(masked, index, char, {"(": ")", "[": "]", "{": "}"}[char])
            if end is None:
                return None
            index = end
        elif char in ")]}":
            return None
        elif char == separator:
            positions.append(index)
        index += 1
    return positions


def _quantity_key(raw: str, masked: str) -> str | None:
    symbol = re.fullmatch(r"\s*(?:HKQuantityTypeIdentifier\s*)?\.\s*([A-Za-z_][A-Za-z0-9_]*)\s*", masked)
    if symbol:
        return symbol.group(1)
    literal = re.fullmatch(
        r'\s*HKQuantityTypeIdentifier\s*\(\s*rawValue\s*:\s*"(HKQuantityTypeIdentifier[A-Za-z0-9_]+)"\s*\)\s*',
        raw,
    )
    if literal:
        identifier = literal.group(1)
        # Preserve the exact raw spelling (including VO2Max); unknown literals
        # remain outside either catalog's approved symbol set.
        return next((symbol for symbol in ALLOWED_QUANTITY_IDENTIFIERS
                     if identifier in ALLOWED_RAW_IDENTIFIERS
                     and identifier.lower() == ("HKQuantityTypeIdentifier" + symbol).lower()), identifier)
    return None


def _parse_quantity_dict_keys(raw_body: str, masked_body: str) -> tuple[set[str], bool]:
    if masked_body.strip() == ":":
        return set(), True
    commas = _top_level_separators(masked_body, ",")
    if commas is None:
        return set(), False
    keys, start = set(), 0
    for end in commas + [len(masked_body)]:
        raw, masked = raw_body[start:end], masked_body[start:end]
        start = end + 1
        if not masked.strip():
            continue
        colons = _top_level_separators(masked, ":")
        if not colons:
            return keys, False
        key = _quantity_key(raw[:colons[0]], masked[:colons[0]])
        if key is None:
            return keys, False
        keys.add(key)
    return keys, True


def _quantity_assignment_code(masked: str, variable: str) -> tuple[str, bool]:
    """Keep only top-level and direct availability-block dictionary accesses."""
    output = list(masked)

    def visit(start, end):
        index = start
        while index < end:
            if masked[index] != "{":
                index += 1
                continue
            close = _extract_balanced(masked, index, "{", "}")
            if close is None or close >= end:
                return False
            conditions = list(re.finditer(r"\bif\s+#available\s*\(", masked[start:index]))
            available = False
            if conditions:
                condition = conditions[-1]
                paren = start + condition.end() - 1
                paren_end = _extract_balanced(masked, paren, "(", ")")
                available = (
                    paren_end is not None and not masked[paren_end + 1:index].strip()
                    and not re.search(r"\belse\s*$", masked[start:start + condition.start()])
                )
            if available:
                if not visit(index + 1, close):
                    return False
            else:
                if re.search(r"\b" + variable + r"\b", masked[index:close + 1]):
                    return False
                output[index:close + 1] = " " * (close + 1 - index)
            index = close + 1
        return True

    ok = visit(0, len(masked))
    return "".join(output), ok


def _quantity_catalog_keys(source: str, masked: str, name: str) -> tuple[set[str], bool]:
    """Static structural check for approved HealthDataCatalog quantity dictionaries.

    Guards against unauthorized HealthKit identifiers and common accidental drift
    in approved static declaration forms; intentionally bounded rather than a
    full Swift semantic compiler.
    """
    declarations = list(re.finditer(
        r"\bstatic\s+let\s+" + re.escape(name)
        + r"\s*:\s*\[\s*HKQuantityTypeIdentifier\s*:\s*MetricDefinition\s*\]\s*=\s*",
        masked,
    ))
    if len(declarations) != 1:
        return set(), False
    start = declarations[0].end()
    if start < len(masked) and masked[start] == "[":
        end = _extract_balanced(masked, start, "[", "]")
        if end is None or _catalog_expression_continues(masked[end + 1:]):
            return set(), False
        return _parse_quantity_dict_keys(source[start + 1:end], masked[start + 1:end])
    if name == "quantityMetrics" or start >= len(masked) or masked[start] != "{":
        return set(), False
    end = _extract_balanced(masked, start, "{", "}")
    call = re.match(r"\s*\(\s*\)", masked[end + 1:]) if end is not None else None
    if call is None or _catalog_expression_continues(masked[end + 1 + call.end():]):
        return set(), False
    raw, body = source[start + 1:end], masked[start + 1:end]
    returned = re.search(r"\breturn\s+([A-Za-z_][A-Za-z0-9_]*)\s*;?\s*$", body)
    if not returned:
        return set(), False
    variable = re.escape(returned.group(1))
    initializers = list(re.finditer(
        r"\bvar\s+" + variable + r"\s*(?::\s*\[\s*HKQuantityTypeIdentifier\s*:\s*MetricDefinition\s*\])?\s*=\s*",
        body,
    ))
    if len(initializers) != 1:
        return set(), False
    initial = initializers[0]
    opening = initial.end()
    closing = _extract_balanced(body, opening, "[", "]")
    if closing is None or _catalog_expression_continues(body[closing + 1:]):
        return set(), False
    keys, ok = _parse_quantity_dict_keys(raw[opening + 1:closing], body[opening + 1:closing])
    # Only the initial literal and static subscript writes are supported.
    remainder = body[:initial.start()] + " " * (closing + 1 - initial.start()) + body[closing + 1:]
    remainder, regions_ok = _quantity_assignment_code(remainder, variable)
    if not regions_ok:
        return keys, False
    if re.search(r"\b(?:var|let)\s+[^=;{}]*\b" + variable + r"\b[^=;{}]*=", remainder):
        return keys, False
    if re.search(r"&\s*\b" + variable + r"\b|\b" + variable
                 + r"\s*(?:\.\s*[A-Za-z_][A-Za-z0-9_]*\s*(?:\(|=)|[+\-*/%&|^]*=(?!=))", remainder):
        return keys, False
    for access in re.finditer(r"\b" + variable + r"\s*\[", remainder):
        opening = access.end() - 1
        closing = _extract_balanced(body, opening, "[", "]")
        if closing is None:
            return keys, False
        tail = remainder[closing + 1:]
        assignment = re.match(r"\s*=(?!=)\s*", tail)
        if assignment:
            key = _quantity_key(raw[opening + 1:closing], body[opening + 1:closing])
            rhs_start = closing + 1 + assignment.end()
            constructor = re.match(
                r"(?:MetricDefinition\s*)?\.\s*init\s*\(|MetricDefinition\s*\(",
                remainder[rhs_start:],
            )
            if key is None or constructor is None:
                return keys, False
            call_open = rhs_start + constructor.end() - 1
            call_close = _extract_balanced(remainder, call_open, "(", ")")
            if call_close is None or _catalog_expression_continues(remainder[call_close + 1:]):
                return keys, False
            keys.add(key)
        elif re.match(r"\s*(?:[+\-*/%&|^]+=?|[!?](?!=)|\.)", tail):
            return keys, False
    return keys, ok


def _catalog_expression_continues(tail: str) -> bool:
    return bool(re.match(r"\s*(?:[.(\[\]?!=+\-*/%&|^]|\bas\b|\bis\b)", tail))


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


def _approved_relay_package(project: str) -> bool:
    """RM4 exception: two first-party libraries from one exact in-repo package."""
    parsed = _parse_openstep_dictionary(project)
    objects = parsed.get("objects", {}) if parsed else {}
    locals_ = {key: value for key, value in objects.items()
               if isinstance(value, dict) and value.get("isa") == "XCLocalSwiftPackageReference"}
    products = {key: value for key, value in objects.items()
                if isinstance(value, dict) and value.get("isa") == "XCSwiftPackageProductDependency"}
    if len(locals_) != 1 or len(products) != 2:
        return False
    ref, local = next(iter(locals_.items()))
    if local != {"isa": "XCLocalSwiftPackageReference", "relativePath": "../../packages/relay-security"}:
        return False
    if {value.get("productName") for value in products.values()} != {"RelayPhone", "RelaySecurity"}:
        return False
    if any(set(value) != {"isa", "package", "productName"} or value["package"] != ref for value in products.values()):
        return False
    for value in objects.values():
        if not isinstance(value, dict):
            continue
        if value.get("isa") == "XCRemoteSwiftPackageReference":
            return False
        if "packageReferences" in value and value["packageReferences"] != [ref]:
            return False
        if "packageProductDependencies" in value and (
            value.get("name") != "HealthBridge" or set(value["packageProductDependencies"]) != set(products)
        ):
            return False
    return True


def _relay_manifest_findings(manifest: str) -> list[str]:
    # The approved app libraries have no remote/binary/plugin dependency. Mac tools
    # in this same package remain separate executable products, never app products.
    code = _strip_swift_comments(manifest)
    if re.search(r"\.\s*(?:package|binaryTarget|plugin|unsafeFlags)\s*\(", code):
        return ["relay package has unapproved external/build dependency"]
    security = re.findall(r'\.target\(name:\s*"RelaySecurity"\s*\)', code)
    phone = re.findall(r'\.target\(name:\s*"RelayPhone",\s*dependencies:\s*\["RelaySecurity"\]\s*\)', code)
    if len(security) != 1 or len(phone) != 1:
        return ["relay app library dependency graph changed"]
    return []


def scan_forbidden(root: Path) -> list[str]:
    """Return privacy/scope violations found in production iOS declarations."""
    findings: list[str] = []
    fixture_root = root.resolve() != APP_ROOT.resolve()
    project_path = root / "HealthBridge.xcodeproj/project.pbxproj"
    approved_relay = project_path.is_file() and _approved_relay_package(project_path.read_text())
    if approved_relay:
        manifest = root.parent.parent / "packages/relay-security/Package.swift"
        if not manifest.is_file():
            findings.append("approved relay package manifest is missing")
            approved_relay = False
        else:
            manifest_findings = _relay_manifest_findings(manifest.read_text())
            findings.extend(manifest_findings)
            approved_relay = not manifest_findings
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
                relay_import = approved_relay and match.group(1) in APPROVED_RELAY_IMPORT_FILES.get(
                    path.relative_to(root).as_posix(), set()
                )
                refresh_import = (
                    match.group(1) == "BackgroundTasks"
                    and path.relative_to(root).as_posix() == "HealthBridge/Sync/OneShotRefresh.swift"
                )
                if match.group(1) not in ALLOWED_APPLE_IMPORTS and not relay_import and not refresh_import:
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
            ("HKQuantityTypeIdentifier", ALLOWED_QUANTITY_IDENTIFIERS),
            ("HKCategoryTypeIdentifier", ALLOWED_CATEGORY_IDENTIFIERS),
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
            allowed = ALLOWED_IDENTIFIER_SYMBOLS.get(match.group(1), set())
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
                if is_health_identifier and identifier not in ALLOWED_RAW_IDENTIFIERS:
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
            for token in (() if _approved_relay_package(source) else PACKAGE_TOKENS):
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
        catalog_source = catalog.read_text(encoding="utf-8")
        catalog_code = _mask_swift_code(catalog_source)
        declared, ok = _quantity_catalog_keys(catalog_source, catalog_code, "quantityMetrics")
        if not ok or declared != CORE_QUANTITY_IDENTIFIERS:
            findings.append("HealthKit quantity catalog differs from the frozen core allowlist")

        if re.search(r"\boptionalEnhancedQuantityMetrics\b", catalog_code):
            optional_declared, ok = _quantity_catalog_keys(catalog_source, catalog_code, "optionalEnhancedQuantityMetrics")
            if not ok or optional_declared != POST_P6_OPTIONAL_QUANTITY_IDENTIFIERS:
                findings.append("HealthKit optional enhanced quantity catalog differs from approved ADR 0010 allowlist")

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
    raw_findings = _raw_pbx_duplicate_findings(project)
    parsed: dict | None = None
    try:
        conversion = subprocess.run(
            ["plutil", "-convert", "json", "-o", "-", "--", "-"],
            input=project,
            text=True,
            capture_output=True,
            timeout=5,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired):
        pass
    else:
        if conversion.returncode == 0:
            try:
                converted = json.loads(conversion.stdout)
            except (json.JSONDecodeError, TypeError):
                pass
            else:
                if isinstance(converted, dict):
                    parsed = converted
    if parsed is None:
        parsed = _parse_openstep_dictionary(project)
    if parsed is None:
        return raw_findings + ["cannot parse Xcode project"]

    objects = parsed.get("objects")
    root_object_id = parsed.get("rootObject")
    if not isinstance(objects, dict) or not isinstance(root_object_id, str):
        return raw_findings + ["cannot verify production HealthBridge target membership"]
    project_ids = [
        identifier
        for identifier, value in objects.items()
        if isinstance(value, dict) and value.get("isa") == "PBXProject"
    ]
    if project_ids != [root_object_id]:
        return raw_findings + ["cannot verify PBXProject rootObject"]
    project_object = objects.get(root_object_id)
    if not isinstance(project_object, dict):
        return raw_findings + ["cannot verify PBXProject rootObject"]

    target_ids = project_object.get("targets")
    if not _is_string_list(target_ids):
        return raw_findings + ["cannot verify production HealthBridge target membership"]
    production_targets: list[dict] = []
    for target_id in target_ids:
        target = objects.get(target_id)
        if not isinstance(target, dict) or target.get("isa") != "PBXNativeTarget":
            return raw_findings + ["cannot verify PBXProject target chain"]
        if (
            target.get("name") == "HealthBridge"
            and target.get("productType") == "com.apple.product-type.application"
        ):
            production_targets.append(target)
    if len(production_targets) != 1:
        return raw_findings + ["cannot verify production HealthBridge target membership"]
    production_target = production_targets[0]

    phase_ids = production_target.get("buildPhases")
    if not _is_string_list(phase_ids):
        return raw_findings + ["cannot verify production HealthBridge Sources phase"]
    source_phases: list[dict] = []
    for phase_id in phase_ids:
        phase = objects.get(phase_id)
        if not isinstance(phase, dict) or not isinstance(phase.get("isa"), str):
            return raw_findings + ["cannot verify production HealthBridge Sources phase"]
        if phase["isa"] == "PBXSourcesBuildPhase":
            source_phases.append(phase)
    if len(source_phases) != 1:
        return raw_findings + ["cannot verify production HealthBridge Sources phase"]
    build_file_ids = source_phases[0].get("files")
    if not _is_string_list(build_file_ids):
        return raw_findings + ["cannot verify production HealthBridge Sources phase"]

    main_group_id = project_object.get("mainGroup")
    main_group = objects.get(main_group_id) if isinstance(main_group_id, str) else None
    if not isinstance(main_group, dict) or main_group.get("isa") != "PBXGroup":
        return raw_findings + ["cannot verify PBXProject mainGroup"]

    parent_groups: dict[str, set[str]] = {}
    for group_id, value in objects.items():
        if not isinstance(value, dict) or value.get("isa") != "PBXGroup":
            continue
        children = value.get("children")
        if not _is_string_list(children):
            return raw_findings + [f"cannot verify PBXGroup {group_id} children"]
        for child_id in children:
            parent_groups.setdefault(child_id, set()).add(group_id)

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

    def resolved_path(
        file_ref_id: str,
        file_reference: dict,
    ) -> tuple[Path | None, Path | None, str | None]:
        chain: list[str] = []
        current = file_ref_id
        seen: set[str] = set()
        while current != main_group_id:
            if current in seen:
                return None, None, "group cycle"
            seen.add(current)
            parents = parent_groups.get(current, set())
            if not parents:
                return None, None, "missing parent group"
            if len(parents) != 1:
                return None, None, "ambiguous parent groups"
            parent_id = next(iter(parents))
            parent = objects.get(parent_id)
            if not isinstance(parent, dict) or parent.get("isa") != "PBXGroup":
                return None, None, "invalid parent group"
            chain.append(parent_id)
            current = parent_id
        if parent_groups.get(main_group_id):
            return None, None, "ambiguous mainGroup parent"

        base = root_resolved
        for group_id in reversed(chain):
            group = objects[group_id]
            source_tree = group.get("sourceTree")
            if source_tree not in {"<group>", "SOURCE_ROOT"}:
                return None, None, f"unsupported sourceTree {source_tree or 'missing'}"
            if source_tree == "SOURCE_ROOT":
                base = root_resolved
            group_path = group.get("path")
            if group_path is not None:
                if not isinstance(group_path, str) or not group_path:
                    return None, None, "invalid group path"
                base, error = append_component(base, group_path)
                if error:
                    return None, None, error
                assert base is not None

        source_tree = file_reference.get("sourceTree")
        if source_tree not in {"<group>", "SOURCE_ROOT"}:
            return None, None, f"unsupported sourceTree {source_tree or 'missing'}"
        raw_path = file_reference.get("path")
        if not isinstance(raw_path, str) or not raw_path:
            return None, None, "missing path"
        if source_tree == "SOURCE_ROOT":
            base = root_resolved
        candidate, error = append_component(base, raw_path)
        if error:
            return None, None, error
        assert candidate is not None
        logical = candidate.relative_to(root_resolved)
        if not candidate.exists() or not candidate.is_file():
            return None, None, "source file does not exist"
        try:
            resolved = candidate.resolve(strict=True)
        except (OSError, RuntimeError):
            return None, None, "source file cannot be resolved"
        if not within_root(resolved):
            return None, None, "escapes project root through symlink"
        return logical, resolved.relative_to(root_resolved), None

    findings = list(raw_findings)
    test_directories = {"healthbridgetests", "healthbridgeuitests"}
    for build_file_id in build_file_ids:
        build_file = objects.get(build_file_id)
        if not isinstance(build_file, dict) or build_file.get("isa") != "PBXBuildFile":
            findings.append(f"cannot verify production source build-file {build_file_id}")
            continue
        file_ref_id = build_file.get("fileRef")
        if not isinstance(file_ref_id, str):
            findings.append(
                f"cannot verify production source build-file {build_file_id} file-reference"
            )
            continue
        file_reference = objects.get(file_ref_id)
        if not isinstance(file_reference, dict) or file_reference.get("isa") != "PBXFileReference":
            findings.append(f"cannot verify production source file-reference {file_ref_id}")
            continue
        logical, resolved, path_error = resolved_path(file_ref_id, file_reference)
        if path_error:
            findings.append(
                f"cannot verify production source file-reference {file_ref_id} path: "
                f"{path_error}"
            )
            continue
        assert logical is not None and resolved is not None
        is_swift = logical.suffix.casefold() == ".swift" or any(
            file_reference.get(key) == "sourcecode.swift"
            for key in ("lastKnownFileType", "explicitFileType")
        )
        if not is_swift:
            continue
        if any(
            part.casefold() in test_directories
            for path in (logical, resolved)
            for part in path.parts
        ):
            findings.append(
                f"{logical}: test-directory Swift belongs to production HealthBridge target"
            )
    return findings


def _is_string_list(value: object) -> bool:
    return isinstance(value, list) and all(isinstance(item, str) for item in value)


def _raw_pbx_duplicate_findings(project: str) -> list[str]:
    tokens = _openstep_tokens(project)
    if tokens is None:
        return ["cannot defensively verify Xcode project structure"]
    try:
        root_opening = tokens.index("{")
    except ValueError:
        return ["cannot defensively verify Xcode project structure"]
    root_entries = _direct_dictionary_entries(tokens, root_opening)
    if root_entries is None:
        return ["cannot defensively verify Xcode project structure"]

    findings: list[str] = []
    findings.extend(_duplicate_entry_findings(root_entries, {"objects", "rootObject"}, "root"))
    object_values = [value for key, value in root_entries if key == "objects"]
    if len(object_values) != 1 or tokens[object_values[0]] != "{":
        return findings + ["cannot defensively verify Xcode project objects"]
    object_entries = _direct_dictionary_entries(tokens, object_values[0])
    if object_entries is None:
        return findings + ["cannot defensively verify Xcode project objects"]

    object_ids: set[str] = set()
    critical_fields = {
        "isa",
        "fileRef",
        "path",
        "sourceTree",
        "lastKnownFileType",
        "explicitFileType",
        "children",
        "files",
        "buildPhases",
        "targets",
        "mainGroup",
        "name",
        "productType",
    }
    for object_id, value_start in object_entries:
        if object_id in object_ids:
            findings.append(f"duplicate object ID {object_id}")
        object_ids.add(object_id)
        if tokens[value_start] != "{":
            continue
        entries = _direct_dictionary_entries(tokens, value_start)
        if entries is None:
            findings.append(f"cannot defensively verify object {object_id}")
            continue
        findings.extend(
            _duplicate_entry_findings(entries, critical_fields, f"object {object_id}")
        )
    return findings


def _duplicate_entry_findings(
    entries: list[tuple[str, int]],
    critical_fields: set[str],
    owner: str,
) -> list[str]:
    counts: dict[str, int] = {}
    for key, _ in entries:
        counts[key] = counts.get(key, 0) + 1
    return [
        f"{owner}: duplicate critical field {key}"
        for key in sorted(critical_fields)
        if counts.get(key, 0) > 1
    ]


def _direct_dictionary_entries(
    tokens: list[str],
    opening: int,
) -> list[tuple[str, int]] | None:
    if opening >= len(tokens) or tokens[opening] != "{":
        return None
    entries: list[tuple[str, int]] = []
    index = opening + 1
    while index < len(tokens) and tokens[index] != "}":
        if tokens[index] in {",", ";"}:
            index += 1
            continue
        key = _openstep_key(tokens[index])
        if index + 2 >= len(tokens) or tokens[index + 1] != "=":
            return None
        value_start = index + 2
        index = value_start
        stack: list[str] = []
        while index < len(tokens):
            token = tokens[index]
            if token in {"{", "("}:
                stack.append(token)
            elif token in {"}", ")"}:
                expected = "{" if token == "}" else "("
                if not stack or stack[-1] != expected:
                    return None
                stack.pop()
            elif token == ";" and not stack:
                break
            index += 1
        if index >= len(tokens) or tokens[index] != ";":
            return None
        entries.append((key, value_start))
        index += 1
    if index >= len(tokens) or tokens[index] != "}":
        return None
    return entries


def _openstep_key(token: str) -> str:
    if len(token) >= 2 and token[0] == token[-1] == '"':
        try:
            value = json.loads(token)
        except json.JSONDecodeError:
            return token
        if isinstance(value, str):
            return value
    return token


def _parse_openstep_dictionary(project: str) -> dict | None:
    tokens = _openstep_tokens(project)
    if not tokens:
        return None

    def parse_value(index: int) -> tuple[object, int] | None:
        if index >= len(tokens):
            return None
        token = tokens[index]
        if token == "{":
            return parse_dictionary(index + 1, explicit=True)
        if token == "(":
            values: list[object] = []
            index += 1
            if index < len(tokens) and tokens[index] == ")":
                return values, index + 1
            while index < len(tokens):
                parsed = parse_value(index)
                if parsed is None:
                    return None
                value, index = parsed
                values.append(value)
                if index < len(tokens) and tokens[index] == ",":
                    index += 1
                    if index < len(tokens) and tokens[index] == ")":
                        return values, index + 1
                    continue
                if index < len(tokens) and tokens[index] == ")":
                    return values, index + 1
                return None
            return None
        if token in {"}", ")", "=", ";", ","}:
            return None
        return _openstep_key(token), index + 1

    def parse_dictionary(
        index: int,
        *,
        explicit: bool,
    ) -> tuple[dict[str, object], int] | None:
        values: dict[str, object] = {}
        while index < len(tokens) and (not explicit or tokens[index] != "}"):
            if tokens[index] in {"{", "(", ")", "=", ";", ","}:
                return None
            key = _openstep_key(tokens[index])
            if key in values or index + 1 >= len(tokens) or tokens[index + 1] != "=":
                return None
            parsed = parse_value(index + 2)
            if parsed is None:
                return None
            value, index = parsed
            if index >= len(tokens) or tokens[index] != ";":
                return None
            values[key] = value
            index += 1
        if explicit:
            if index >= len(tokens) or tokens[index] != "}":
                return None
            index += 1
        return values, index

    if tokens and tokens[0] == "{":
        parsed = parse_value(0)
    else:
        parsed = parse_dictionary(0, explicit=False)
    if parsed is None:
        return None
    value, index = parsed
    if index != len(tokens) or not isinstance(value, dict):
        return None
    return value


def _openstep_tokens(project: str) -> list[str] | None:
    tokens: list[str] = []
    index = 0
    punctuation = set("{}()=;,")
    while index < len(project):
        current = project[index]
        following = project[index + 1] if index + 1 < len(project) else ""
        if current.isspace():
            index += 1
            continue
        if current == "/" and following == "*":
            end = project.find("*/", index + 2)
            if end < 0:
                return None
            index = end + 2
            continue
        if current == "/" and following == "/":
            end = project.find("\n", index + 2)
            index = len(project) if end < 0 else end + 1
            continue
        if current == '"':
            start = index
            index += 1
            while index < len(project):
                if project[index] == "\\":
                    index += 2
                    continue
                if project[index] == '"':
                    index += 1
                    tokens.append(project[start:index])
                    break
                index += 1
            else:
                return None
            continue
        if current in punctuation:
            tokens.append(current)
            index += 1
            continue
        start = index
        while index < len(project):
            current = project[index]
            following = project[index + 1] if index + 1 < len(project) else ""
            if (
                current.isspace()
                or current in punctuation
                or current == '"'
                or (current == "/" and following in {"/", "*"})
            ):
                break
            index += 1
        if start == index:
            return None
        tokens.append(project[start:index])
    return tokens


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
