"""仅用标准库派生手机外观、Asset Catalog 和原生矢量路径。"""

import copy
import json
import re
import sys
from pathlib import Path
import xml.etree.ElementTree as ET

brand, work, staging = map(Path, sys.argv[1:])
ns = {"s": "http://www.w3.org/2000/svg"}
ET.register_namespace("", ns["s"])
ios = ET.parse(brand / "healthbridge-ios.svg")
dark = ET.parse(brand / "openhealth-dark.svg")

# 保留手机端的全部路径和变换（含下片 Volt），只映射夜色材质。
night = copy.deepcopy(ios)
night_root = night.getroot()
night_root.remove(night_root.find("s:g", ns))  # 隐藏满出血底板。
night_defs = night_root.find("s:defs", ns)
night_defs.clear()
for gradient in dark.getroot().find("s:defs", ns):
    gradient = copy.deepcopy(gradient)
    gradient.set("id", gradient.get("id").replace("sol62-dark-", "sol62-ios-"))
    night_defs.append(gradient)
night_parts = night_root.find("s:g", ns).findall("s:g", ns)
dark_assembly = dark.getroot().findall("s:g", ns)[1]
dark_parts = dark_assembly.findall("s:g", ns)


def material_key(element, prefix):
    for attribute in ("fill", "stroke"):
        value = element.get(attribute, "")
        if value.startswith(f"url(#{prefix}"):
            return attribute, value.replace(prefix, "sol62-")
    return None  # 每片的首个实体路径是投影层，不依赖其颜色字面量。


# 用渐变引用识别语义层，组件内对应优先；Volt 从上片移至下片时仍取同一材质。
dark_materials = {material_key(p, "sol62-dark-"): p for p in dark_assembly.iterfind(".//s:path", ns)}
paint_attributes = ("fill", "fill-opacity", "stroke", "stroke-opacity", "opacity")
for night_part, dark_part in zip(night_parts, dark_parts):
    materials = dict(dark_materials)
    materials.update({material_key(p, "sol62-dark-"): p for p in dark_part.findall("s:path", ns)})
    for element in night_part.findall("s:path", ns):
        source = materials[material_key(element, "sol62-ios-")]
        for attribute in paint_attributes:
            if attribute in source.attrib:
                element.set(attribute, source.get(attribute).replace("sol62-dark-", "sol62-ios-"))
            else:
                element.attrib.pop(attribute, None)
night.write(work / "ios-dark.svg", encoding="utf-8", xml_declaration=True)

# Tinted 沿用月白手机材质和相同姿态，去底板，并将所有颜色转为灰阶。
tinted = copy.deepcopy(ios)
tinted_root = tinted.getroot()
tinted_root.remove(tinted_root.find("s:g", ns))
for element in tinted_root.iter():
    for attribute in ("fill", "stroke", "stop-color"):
        color = element.get(attribute, "")
        if re.fullmatch(r"#[0-9a-fA-F]{6}", color):
            r, g, b = (int(color[i:i + 2], 16) for i in (1, 3, 5))
            level = round(0.2126 * r + 0.7152 * g + 0.0722 * b)
            element.set(attribute, f"#{level:02X}{level:02X}{level:02X}")
tinted.write(work / "ios-tinted.svg", encoding="utf-8", xml_declaration=True)

catalog = staging / "apps/ios-healthbridge/HealthBridge/Assets.xcassets"
appicon = catalog / "AppIcon.appiconset"
appicon.mkdir(parents=True, exist_ok=True)
info = {"author": "xcode", "version": 1}
(catalog / "Contents.json").write_text(json.dumps({"info": info}, indent=2) + "\n")
images = []
for appearance in ("Any", "Dark", "Tinted"):
    entry = {"filename": f"AppIcon-{appearance}.png", "idiom": "universal", "platform": "ios", "size": "1024x1024"}
    if appearance != "Any":
        entry["appearances"] = [{"appearance": "luminosity", "value": appearance.lower()}]
    images.append(entry)
(appicon / "Contents.json").write_text(json.dumps({"images": images, "info": info}, indent=2) + "\n")


def matrix(transform):
    """SVG 变换列表按从右向左作用于坐标。"""
    result = (1.0, 1.0, 0.0, 0.0)
    for operation, arguments in re.findall(r"(translate|scale)\(([^)]+)\)", transform):
        values = list(map(float, re.findall(r"[-+]?(?:\d*\.)?\d+", arguments)))
        sx, sy, tx, ty = result
        if operation == "translate":
            result = sx, sy, tx + sx * values[0], ty + sy * (values[1] if len(values) > 1 else 0)
        else:
            result = sx * values[0], sy * values[-1], tx, ty
    return result


def swift_path(element):
    tokens = re.findall(r"[A-Za-z]|[-+]?(?:\d*\.)?\d+", element.get("d"))
    statements = []
    x = y = 0.0
    while tokens:
        command = tokens.pop(0)
        count = {"M": 2, "L": 2, "C": 6, "H": 1, "V": 1, "Z": 0}[command]
        values = [float(tokens.pop(0)) for _ in range(count)]
        if command in ("M", "L", "C"):
            x, y = values[-2:]
        elif command == "H":
            x = values[0]
        elif command == "V":
            y = values[0]
        point = f"CGPoint(x: {x:g}, y: {y:g})"
        if command == "M":
            statements.append(f"part.move(to: {point})")
        elif command in ("L", "H", "V"):
            statements.append(f"part.addLine(to: {point})")
        elif command == "C":
            a, b, c, d = values[:4]
            statements.append(f"part.addCurve(to: {point}, control1: CGPoint(x: {a:g}, y: {b:g}), control2: CGPoint(x: {c:g}, y: {d:g}))")
        else:
            statements.append("part.closeSubpath()")
    sx, sy, tx, ty = matrix(element.get("transform", ""))
    statements.append(f"path.addPath(part, transform: CGAffineTransform(a: {sx:g}, b: 0, c: 0, d: {sy:g}, tx: {tx:g}, ty: {ty:g}))")
    return "        do {\n            var part = Path()\n" + "\n".join("            " + line for line in statements) + "\n        }\n"


mono = ET.parse(brand / "openhealth-monochrome.svg").getroot().find("s:g", ns)
sx, sy, tx, ty = matrix(mono.get("transform"))
source = '''// 由 apps/brand/still-chamber/generate_app_icons.sh 从单色 SVG 生成，请勿手改路径。
import AppKit
import SwiftUI

struct StillChamberMarkShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
'''
source += "".join(swift_path(element) for element in mono.findall("s:path", ns))
source += f'''        path = path.applying(CGAffineTransform(a: {sx:g}, b: 0, c: 0, d: {sy:g}, tx: {tx:g}, ty: {ty:g}))
        let scale = min(rect.width, rect.height) / 1024
        return path.applying(CGAffineTransform(a: scale, b: 0, c: 0, d: scale,
                                              tx: rect.midX - 512 * scale, ty: rect.midY - 512 * scale))
    }}
}}

@MainActor enum StillChamberBrandMark {{
    static let menuBarImage: NSImage = {{
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: true) {{ rect in
            guard let context = NSGraphicsContext.current?.cgContext else {{ return false }}
            context.setFillColor(CGColor(gray: 0, alpha: 1))
            context.addPath(StillChamberMarkShape().path(in: rect).cgPath)
            context.fillPath()
            return true
        }}
        image.isTemplate = true
        image.accessibilityDescription = "OpenHealth"
        return image
    }}()
}}
'''
swift_output = staging / "apps/macos-openhealth/Sources/OpenHealthMac/StillChamberBrandMark.swift"
swift_output.parent.mkdir(parents=True, exist_ok=True)
swift_output.write_text(source)
