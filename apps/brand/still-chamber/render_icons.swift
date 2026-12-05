import AppKit
import CoreGraphics

let brand = URL(fileURLWithPath: CommandLine.arguments[1])
let work = URL(fileURLWithPath: CommandLine.arguments[2])

// 连续曲率圆角：Apple 传统图标模板的三段三次贝塞尔角部近似。
// r=185 的过渡从距角 1.52866483r 处开始，避免普通圆弧接直线的突变。
func continuousTile(in rect: CGRect, radius: CGFloat) -> CGPath {
    let path = CGMutablePath()
    let r = radius
    let a: CGFloat = 1.52866483
    let points: [(CGPoint, CGPoint, CGPoint)] = [
        (CGPoint(x: 1.08849323, y: 0), CGPoint(x: 0.86840689, y: 0), CGPoint(x: 0.66993427, y: 0.065496)),
        (CGPoint(x: 0.37282392, y: 0.16905899), CGPoint(x: 0.16905899, y: 0.37282392), CGPoint(x: 0.065496, y: 0.66993427)),
        (CGPoint(x: 0, y: 0.86840689), CGPoint(x: 0, y: 1.08849323), CGPoint(x: 0, y: a))
    ]
    let corners = [
        CGAffineTransform(a: -r, b: 0, c: 0, d: r, tx: rect.maxX, ty: rect.minY),
        CGAffineTransform(a: 0, b: -r, c: -r, d: 0, tx: rect.maxX, ty: rect.maxY),
        CGAffineTransform(a: r, b: 0, c: 0, d: -r, tx: rect.minX, ty: rect.maxY),
        CGAffineTransform(a: 0, b: r, c: r, d: 0, tx: rect.minX, ty: rect.minY)
    ]
    path.move(to: CGPoint(x: rect.minX + a * r, y: rect.minY))
    for transform in corners {
        path.addLine(to: CGPoint(x: a, y: 0).applying(transform))
        for (c1, c2, end) in points {
            path.addCurve(to: end.applying(transform), control1: c1.applying(transform), control2: c2.applying(transform))
        }
    }
    path.closeSubpath()
    return path
}

func render(_ input: URL, name: String, alpha: Bool, macTemplate: Bool = false) throws {
    // 解码失败必须在导出期失败，避免把空白品牌资产送入应用打包。
    guard let image = NSImage(contentsOf: input) else {
        throw NSError(domain: "StillChamber", code: 1, userInfo: [NSLocalizedDescriptionKey: "无法读取 SVG：\(input.path)"])
    }
    let context = CGContext(data: nil, width: 1024, height: 1024, bitsPerComponent: 8,
                            bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: (alpha ? CGImageAlphaInfo.premultipliedLast : .noneSkipLast).rawValue)!
    let graphics = NSGraphicsContext(cgContext: context, flipped: false)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = graphics
    context.clear(CGRect(x: 0, y: 0, width: 1024, height: 1024))
    graphics.imageInterpolation = .high
    if macTemplate {
        let rect = CGRect(x: 100, y: 100, width: 824, height: 824)
        let tile = continuousTile(in: rect, radius: 185)
        context.saveGState()
        context.setShadow(offset: CGSize(width: 0, height: -9), blur: 15,
                          color: CGColor(gray: 0, alpha: 0.19))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.addPath(tile)
        context.fillPath()
        context.restoreGState()
        context.saveGState()
        context.addPath(tile)
        context.clip()
        image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
        context.addPath(tile)
        context.setStrokeColor(CGColor(gray: 0, alpha: 0.10))
        context.setLineWidth(1.5)  // 裁切后只保留 0.75 px 内描边。
        context.strokePath()
        context.restoreGState()
    } else {
        image.draw(in: CGRect(x: 0, y: 0, width: 1024, height: 1024), from: .zero, operation: .sourceOver, fraction: 1)
    }
    NSGraphicsContext.restoreGraphicsState()
    let bitmap = NSBitmapImageRep(cgImage: context.makeImage()!)
    try bitmap.representation(using: .png, properties: [:])!.write(to: work.appendingPathComponent(name))
}

try render(brand.appendingPathComponent("openhealth-mac.svg"), name: "mac.png", alpha: true, macTemplate: true)
try render(brand.appendingPathComponent("healthbridge-ios.svg"), name: "AppIcon-Any.png", alpha: false)
try render(work.appendingPathComponent("ios-dark.svg"), name: "AppIcon-Dark.png", alpha: true)
try render(work.appendingPathComponent("ios-tinted.svg"), name: "AppIcon-Tinted.png", alpha: true)
