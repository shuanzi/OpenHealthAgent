import SwiftUI
import OpenHealthMacCore

struct MacBridgeStyle {
    let dark: Bool
    let highContrast: Bool
    init(scheme: ColorScheme = .light, contrast: ColorSchemeContrast = .standard) {
        dark = scheme == .dark; highContrast = contrast == .increased
    }
    var canvas: Color { Color(hex: dark ? (highContrast ? 0x000000 : 0x0B0B0D) : 0xFFFFFF) }
    var sidebar: Color { Color(hex: dark ? 0x141416 : 0xF4F4F4) }
    var surface: Color { Color(hex: dark ? 0x1C1C1F : 0xF4F4F4) }
    var elevated: Color { Color(hex: dark ? 0x242428 : 0xFFFFFF) }
    var ink: Color { Color(hex: dark ? 0xF5F5F7 : 0x000000) }
    var secondary: Color { Color(hex: dark ? (highContrast ? 0xC7C7CC : 0xA1A1A6) : (highContrast ? 0x3F3F3F : 0x5B5B5B)) }
    var tertiary: Color { Color(hex: dark ? (highContrast ? 0xAEAEB2 : 0x727278) : (highContrast ? 0x5B5B5B : 0x8A8A8A)) }
    var line: Color { Color(hex: dark ? (highContrast ? 0x8E8E93 : 0x2C2C30) : (highContrast ? 0x5B5B5B : 0xDCDCDC)) }
    var chartGrid: Color { dark && !highContrast ? Color(hex: 0x47474F) : line }
    var hatchInk: Color { tertiary.opacity(dark || highContrast ? 0.85 : 0.5) }
    var hatchBorder: Color { dark && !highContrast ? Color(hex: 0x94949C) : tertiary }
    var selected: Color { Color(hex: dark ? 0x242428 : 0x000000) }
    var volt: Color { Color(hex: 0xF5FD50) }
    var borderWidth: CGFloat { highContrast ? 1.5 : 1 }
    func hrZone(_ zone: Int) -> Color {
        let light: [UInt] = [0xB8BEC8, 0x7A95B8, 0x3D6EA8, 0x243C6E, 0x111827]
        let darkColors: [UInt] = [0x525660, 0x6B89B0, 0x6C9BFF, 0xA3BFFF, 0xF5F5F7]
        guard (1...5).contains(zone) else { return tertiary }
        return Color(hex: (dark ? darkColors : light)[zone - 1])
    }

    func stage(_ stage: SleepStage) -> Color {
        let light: [SleepStage: UInt] = [.awake: 0xD95338, .rem: 0x4AA3D8, .core: 0x3361B5, .deep: 0x1B2854, .asleep: 0x7D8FA8, .inBed: 0xD1D1D6, .unknown: 0x8E8E93]
        let darkColors: [SleepStage: UInt] = [.awake: 0xFF7458, .rem: 0x62C8F5, .core: 0x6C9BFF, .deep: 0x4E67C8, .asleep: 0x8EA4C4, .inBed: 0x48484E, .unknown: 0x7A7A82]
        return Color(hex: (dark ? darkColors : light)[stage]!)
    }
}
private struct PaletteKey: EnvironmentKey { static let defaultValue = MacBridgeStyle() }
extension EnvironmentValues {
    var palette: MacBridgeStyle { get { self[PaletteKey.self] } set { self[PaletteKey.self] = newValue } }
}
extension Color {
    init(hex: UInt) { self.init(.sRGB, red: Double((hex >> 16) & 255) / 255, green: Double((hex >> 8) & 255) / 255, blue: Double(hex & 255) / 255, opacity: 1) }
}

enum BadgeTone { case neutral, healthy, info, warning, danger }
struct StatusBadge: View {
    @Environment(\.palette) private var style
    let text: String
    var tone: BadgeTone = .neutral
    private var color: Color {
        switch tone {
        case .neutral: style.secondary
        case .healthy: Color(hex: style.dark ? 0x4ADE80 : 0x166534)
        case .info: Color(hex: style.dark ? 0x60A5FA : 0x1D4ED8)
        case .warning: Color(hex: style.dark ? 0xFBBF24 : 0x9A5204)
        case .danger: Color(hex: style.dark ? 0xF87171 : 0xB42318)
        }
    }
    var body: some View {
        Text(text).font(.caption2.weight(.medium)).monospacedDigit().lineLimit(1)
            .padding(.horizontal, 8).padding(.vertical, 4).foregroundStyle(color)
            .background(color.opacity(style.highContrast ? 0.04 : 0.07), in: Capsule())
            .overlay(Capsule().stroke(color.opacity(style.highContrast ? 1 : 0.25), lineWidth: style.borderWidth))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: text))
    }
}
struct Card<Content: View>: View {
    @Environment(\.palette) private var style
    var secondary = false
    var radius: CGFloat = 14
    var verticalPadding: CGFloat = 20
    @ViewBuilder let content: Content
    var body: some View {
        content.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 20).padding(.vertical, verticalPadding)
            .background(secondary ? style.surface : style.elevated, in: RoundedRectangle(cornerRadius: radius))
            .overlay(RoundedRectangle(cornerRadius: radius).stroke(style.line, lineWidth: style.borderWidth))
    }
}
struct InfoButton: View {
    @Environment(\.palette) private var style
    let title: String
    let text: String
    @State private var presented = false
    var body: some View {
        Button { presented = true } label: { Image(systemName: "info.circle").frame(width: 28, height: 28) }
            .buttonStyle(.plain).foregroundStyle(style.secondary).accessibilityLabel(title)
            .popover(isPresented: $presented, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 16) {
                    HStack {
                        Text(title).font(.headline); Spacer()
                        Button { presented = false } label: { Image(systemName: "xmark").frame(width: 28, height: 28) }
                            .keyboardShortcut(.cancelAction).accessibilityLabel("关闭说明")
                    }
                    Text(text).font(.body).fixedSize(horizontal: false, vertical: true)
                }.padding(20).frame(width: 360).monospacedDigit()
                    .foregroundStyle(style.ink).background(style.elevated)
            }
    }
}
struct MetricValue: View {
    @Environment(\.palette) private var style
    let value: TriStateMetricValue<Double>
    var unit = ""
    var large = false
    var compact = false
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Text(value.value.map { formatNumber($0) } ?? "—")
                .font(large ? .system(size: 32, weight: .medium) : .body)
                .foregroundStyle(value.isMissing ? style.tertiary : style.ink)
            if !value.isMissing && !unit.isEmpty { Text(unit).font(.subheadline).foregroundStyle(style.secondary) }
            if value.isZero {
                if compact { Text("○").font(.caption).accessibilityLabel("实测为零值") }
                else { StatusBadge(text: "实测为 0") }
            }
            if value.isMissing && !compact { Text("暂无数据").font(.caption).foregroundStyle(style.tertiary) }
        }.monospacedDigit().fixedSize(horizontal: true, vertical: false)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(value.isMissing ? "暂无数据，该日无入库记录" : "\(value.value.map { formatNumber($0) } ?? "") \(unit)\(value.isZero ? "，实测为零值" : "")")
    }
}
func formatNumber(_ value: Double) -> String {
    DesktopDisplay.number(value)
}
func displayUnit(_ unit: String, metric: HealthMetricType? = nil) -> String {
    switch unit {
    case "count": metric == .steps ? "步" : metric == .bmi ? "指数" : "次"
    case "h": "小时"
    case "min": "分钟"
    case "m": "米"
    case "kcal": "千卡"
    case "bpm": "次/分"
    case "ms": "毫秒"
    case "ml/kg/min": "mL/kg·min"
    default: unit
    }
}
func displayTime(_ value: String?) -> String { DesktopDisplay.recordedTime(value) }
func sourceName(_ value: String?) -> String { value.flatMap { $0.isEmpty ? nil : $0 } ?? "未标注来源" }

struct TriStateLegend: View {
    @Environment(\.palette) private var style
    var body: some View {
        HStack(spacing: 16) { Text("■ 正值"); Text("○ 实测为 0"); Text("▨ 暂无数据 / 缺项") }
            .font(.caption).foregroundStyle(style.secondary)
    }
}
struct PageControls: View {
    let model: WorkspaceModel
    let kind: PageKind
    var body: some View {
        let page = model.page(kind)
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text("第 \(page.pageNumber) 页 · 本页 \(page.itemCount) 条")
                if kind == .workouts, page.itemCount > 0 {
                    Text("记录 \((page.pageNumber - 1) * 20 + 1)–\((page.pageNumber - 1) * 20 + page.itemCount)")
                }
            }.font(.caption).foregroundStyle(.secondary)
            if page.isLoading { ProgressView().controlSize(.small).accessibilityLabel("正在刷新本页") }
            Spacer()
            Button("上一页") { model.movePage(kind, forward: false) }.disabled(!page.canGoBack || model.isLoading)
            Button("下一页") { model.movePage(kind, forward: true) }.disabled(!page.canGoNext || model.isLoading)
        }.controlSize(.regular).monospacedDigit().frame(minHeight: 28)
    }
}
struct LocalPageControls<Item>: View {
    let page: LocalPage<Item>
    let move: (Int) -> Void
    var alwaysVisible = false
    var body: some View {
        if alwaysVisible || page.count > 1 {
            HStack(spacing: 10) {
                Text(page.label).font(.caption).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Button("上一页") { move(page.number - 1) }.disabled(page.number <= 1)
                Button("下一页") { move(page.number + 1) }.disabled(page.number >= page.count)
            }.monospacedDigit().frame(minHeight: 28)
        }
    }
}
struct LoadingRows: View {
    @Environment(\.palette) private var style
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        VStack(spacing: 12) {
            ForEach(0..<5) { _ in RoundedRectangle(cornerRadius: 5).fill(style.surface).frame(height: 24) }
        }.padding(.vertical, 12).accessibilityLabel("正在加载记录")
            .transaction { if reduceMotion { $0.animation = nil } }
    }
}
let scopeNote = "展示范围为本机已入库数据，不等同于 Apple 健康中的全量历史记录。"
