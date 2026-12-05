#!/bin/bash
set -euo pipefail

BRAND_ROOT="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$BRAND_ROOT/../../.." && pwd)"
WORK_DIR="$(mktemp -d /tmp/openhealth-mac-logo-icons.XXXXXX)"
cleanup() { rm -rf "$WORK_DIR"; }
trap cleanup EXIT
trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM
trap 'cleanup; exit 129' HUP
STAGING="$WORK_DIR/staged"

# SVG 是唯一可编辑母版；PNG、ICNS 和 Swift 路径均由它派生。
/usr/bin/python3 "$BRAND_ROOT/prepare_icons.py" "$BRAND_ROOT" "$WORK_DIR" "$STAGING"
mkdir -p "$WORK_DIR/module-cache"
/usr/bin/swift -module-cache-path "$WORK_DIR/module-cache" \
    "$BRAND_ROOT/render_icons.swift" "$BRAND_ROOT" "$WORK_DIR"

ICONSET="$WORK_DIR/OpenHealthMac.iconset"
mkdir -p "$ICONSET" "$STAGING/apps/macos-openhealth/Resources"
for size in 16 32 128 256 512; do
    /usr/bin/sips -z "$size" "$size" "$WORK_DIR/mac.png" --out "$ICONSET/icon_${size}x${size}.png" >/dev/null
    double=$((size * 2))
    /usr/bin/sips -z "$double" "$double" "$WORK_DIR/mac.png" --out "$ICONSET/icon_${size}x${size}@2x.png" >/dev/null
done
/usr/bin/iconutil -c icns "$ICONSET" -o "$STAGING/apps/macos-openhealth/Resources/AppIcon.icns"
/usr/bin/iconutil -c iconset "$STAGING/apps/macos-openhealth/Resources/AppIcon.icns" -o "$WORK_DIR/Verified.iconset"

APPICON="$STAGING/apps/ios-healthbridge/HealthBridge/Assets.xcassets/AppIcon.appiconset"
for appearance in Any Dark Tinted; do
    install -m 644 "$WORK_DIR/AppIcon-$appearance.png" "$APPICON/AppIcon-$appearance.png"
done
# 全部渲染、打包与解包校验成功后，再发布整批产物。
/usr/bin/python3 "$BRAND_ROOT/publish_icons.py" "$STAGING" "$REPO_ROOT"
printf '%s\n' '已从 Still Chamber SVG 重建 macOS ICNS、iOS Any/Dark/Tinted 及 Swift 模板路径。'
