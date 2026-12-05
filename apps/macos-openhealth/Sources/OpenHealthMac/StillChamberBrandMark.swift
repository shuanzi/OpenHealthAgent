// 由 apps/brand/still-chamber/generate_app_icons.sh 从单色 SVG 生成，请勿手改路径。
import AppKit
import SwiftUI

struct StillChamberMarkShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        do {
            var part = Path()
            part.move(to: CGPoint(x: 176, y: 546))
            part.addCurve(to: CGPoint(x: 220, y: 342), control1: CGPoint(x: 168, y: 477), control2: CGPoint(x: 183, y: 406))
            part.addLine(to: CGPoint(x: 273, y: 251))
            part.addCurve(to: CGPoint(x: 393, y: 174), control1: CGPoint(x: 301, y: 202), control2: CGPoint(x: 340, y: 174))
            part.addLine(to: CGPoint(x: 693, y: 174))
            part.addCurve(to: CGPoint(x: 822, y: 294), control1: CGPoint(x: 771, y: 174), control2: CGPoint(x: 822, y: 224))
            part.addLine(to: CGPoint(x: 822, y: 324))
            part.addCurve(to: CGPoint(x: 786, y: 365), control1: CGPoint(x: 822, y: 345), control2: CGPoint(x: 807, y: 362))
            part.addLine(to: CGPoint(x: 729, y: 373))
            part.addCurve(to: CGPoint(x: 622, y: 426), control1: CGPoint(x: 685, y: 379), control2: CGPoint(x: 651, y: 398))
            part.addLine(to: CGPoint(x: 588, y: 449))
            part.addCurve(to: CGPoint(x: 435, y: 499), control1: CGPoint(x: 542, y: 491), control2: CGPoint(x: 494, y: 507))
            part.addLine(to: CGPoint(x: 355, y: 487))
            part.addCurve(to: CGPoint(x: 244, y: 529), control1: CGPoint(x: 309, y: 480), control2: CGPoint(x: 275, y: 497))
            part.addLine(to: CGPoint(x: 211, y: 562))
            part.addCurve(to: CGPoint(x: 176, y: 546), control1: CGPoint(x: 198, y: 576), control2: CGPoint(x: 179, y: 567))
            part.closeSubpath()
            path.addPath(part, transform: CGAffineTransform(a: 1, b: 0, c: 0, d: 1, tx: 0, ty: -10))
        }
        do {
            var part = Path()
            part.move(to: CGPoint(x: 839, y: 478))
            part.addCurve(to: CGPoint(x: 856, y: 493), control1: CGPoint(x: 849, y: 476), control2: CGPoint(x: 856, y: 483))
            part.addCurve(to: CGPoint(x: 810, y: 669), control1: CGPoint(x: 859, y: 555), control2: CGPoint(x: 842, y: 615))
            part.addLine(to: CGPoint(x: 749, y: 773))
            part.addCurve(to: CGPoint(x: 627, y: 850), control1: CGPoint(x: 721, y: 823), control2: CGPoint(x: 680, y: 850))
            part.addLine(to: CGPoint(x: 333, y: 850))
            part.addCurve(to: CGPoint(x: 204, y: 726), control1: CGPoint(x: 254, y: 850), control2: CGPoint(x: 204, y: 799))
            part.addLine(to: CGPoint(x: 204, y: 667))
            part.addCurve(to: CGPoint(x: 240, y: 632), control1: CGPoint(x: 204, y: 647), control2: CGPoint(x: 219, y: 632))
            part.addLine(to: CGPoint(x: 308, y: 632))
            part.addCurve(to: CGPoint(x: 449, y: 603), control1: CGPoint(x: 361, y: 632), control2: CGPoint(x: 408, y: 620))
            part.addLine(to: CGPoint(x: 550, y: 552))
            part.addCurve(to: CGPoint(x: 694, y: 526), control1: CGPoint(x: 595, y: 529), control2: CGPoint(x: 641, y: 520))
            part.addLine(to: CGPoint(x: 751, y: 532))
            part.addCurve(to: CGPoint(x: 826, y: 493), control1: CGPoint(x: 783, y: 535), control2: CGPoint(x: 806, y: 521))
            part.addCurve(to: CGPoint(x: 839, y: 478), control1: CGPoint(x: 831, y: 486), control2: CGPoint(x: 834, y: 480))
            part.closeSubpath()
            path.addPath(part, transform: CGAffineTransform(a: 1, b: 0, c: 0, d: 1, tx: 0, ty: 10))
        }
        path = path.applying(CGAffineTransform(a: 1.18, b: 0, c: 0, d: 1.18, tx: -94.52, ty: -92.16))
        let scale = min(rect.width, rect.height) / 1024
        return path.applying(CGAffineTransform(a: scale, b: 0, c: 0, d: scale,
                                              tx: rect.midX - 512 * scale, ty: rect.midY - 512 * scale))
    }
}

@MainActor enum StillChamberBrandMark {
    static let menuBarImage: NSImage = {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.setFillColor(CGColor(gray: 0, alpha: 1))
            context.addPath(StillChamberMarkShape().path(in: rect).cgPath)
            context.fillPath()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "OpenHealth"
        return image
    }()
}
