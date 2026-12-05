#!/bin/bash
set -euo pipefail

# Build caches and app bundles live outside the checkout by default.
PACKAGE_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRATCH_PATH="${OHA_MAC_SCRATCH_PATH:-/tmp/openhealth-mac-build}"
OUTPUT_DIR="${OHA_MAC_OUTPUT_DIR:-/tmp/openhealth-mac-app}"
CONFIGURATION="${OHA_MAC_CONFIGURATION:-release}"
APP_PATH="$OUTPUT_DIR/OpenHealthMac.app"
APP_ICON="$PACKAGE_ROOT/Resources/AppIcon.icns"

# 缺图标时在构建前停止，避免生成已签名但缺品牌资源的应用。
if [[ ! -f "$APP_ICON" ]]; then
    printf '%s\n' 'Missing Resources/AppIcon.icns; run apps/brand/still-chamber/generate_app_icons.sh.' >&2
    exit 1
fi

swift build --package-path "$PACKAGE_ROOT" --scratch-path "$SCRATCH_PATH" -c "$CONFIGURATION" --product OpenHealthMac
BIN_DIR="$(swift build --package-path "$PACKAGE_ROOT" --scratch-path "$SCRATCH_PATH" -c "$CONFIGURATION" --show-bin-path)"
mkdir -p "$APP_PATH/Contents/MacOS" "$APP_PATH/Contents/Resources"
install -m 755 "$BIN_DIR/OpenHealthMac" "$APP_PATH/Contents/MacOS/OpenHealthMac"
install -m 644 "$APP_ICON" "$APP_PATH/Contents/Resources/AppIcon.icns"
/usr/bin/python3 -c '
import os, plistlib, sys

info = {
    "CFBundleExecutable": "OpenHealthMac",
    "CFBundleIdentifier": "local.openhealth.mac",
    "CFBundleName": "OpenHealth Mac",
    "CFBundleDisplayName": "OpenHealth Mac",
    "CFBundleIconFile": "AppIcon",
    "CFBundlePackageType": "APPL",
    "CFBundleShortVersionString": "0.1.0",
    "CFBundleVersion": "1",
    "LSMinimumSystemVersion": "14.0",
    "NSHighResolutionCapable": True,
    "NSPrincipalClass": "NSApplication",
    "NSAppTransportSecurity": {"NSAllowsLocalNetworking": True},
    "NSCameraUsageDescription": "用于扫描家人手机上的 HealthBridge 配对回码二维码。",
}
for variable, key in (
    ("OHA_PYTHON_EXECUTABLE", "OHADefaultPythonExecutable"),
    ("OHA_SERVER_PYTHONPATH", "OHADefaultServerPythonPath"),
    ("OHA_KEYCHAIN_HELPER", "OHAKeychainHelperPath"),
):
    if value := os.environ.get(variable):
        info[key] = value
with open(sys.argv[1], "wb") as output:
    plistlib.dump(info, output)
' "$APP_PATH/Contents/Info.plist"
/usr/bin/plutil -lint "$APP_PATH/Contents/Info.plist"
# Ad-hoc signing has no entitlements file and needs no Apple account / Access Group.
/usr/bin/codesign --force --sign - "$APP_PATH"
/usr/bin/codesign --verify --deep --strict "$APP_PATH"
ENTITLEMENTS="$(/usr/bin/codesign -d --entitlements :- "$APP_PATH" 2>/dev/null)"
if [[ "$ENTITLEMENTS" == *keychain-access-groups* ]]; then
    printf '%s\n' 'Unexpected Keychain Access Group entitlement; bundle rejected.' >&2
    exit 1
fi
printf 'App bundle: %s\n' "$APP_PATH"
