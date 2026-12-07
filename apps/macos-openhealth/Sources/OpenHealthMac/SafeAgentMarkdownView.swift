import SwiftUI
import OpenHealthMacCore

struct SafeAgentMarkdownView: View {
    @Environment(\.palette) private var style
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let rawMarkdown: String
    let document: SafeMarkdownDocument
    let compact: Bool
    @State private var renderMode: SafeMarkdownRenderMode = .formatted

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if rawMarkdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text("暂无正文").font(.callout).foregroundStyle(style.tertiary)
            } else {
                HStack(spacing: 8) {
                    Text("复盘与归档正文").font(.caption.weight(.semibold)).foregroundStyle(style.secondary)
                    if document.hasFallbackBlocks {
                        Text("· 含原文保留段").font(.caption2).foregroundStyle(style.tertiary)
                    }
                    Spacer(minLength: 0)
                    Picker("正文显示模式", selection: $renderMode) {
                        Text("排版").tag(SafeMarkdownRenderMode.formatted)
                        Text("原文").tag(SafeMarkdownRenderMode.rawSource)
                    }.labelsHidden().pickerStyle(.segmented).controlSize(.small)
                        .frame(width: 112).accessibilityLabel("正文显示模式")
                }
                if renderMode == .rawSource {
                    Text(verbatim: rawMarkdown).font(.system(.callout, design: .monospaced))
                        .lineSpacing(4).fixedSize(horizontal: false, vertical: true)
                        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
                        .background(style.surface, in: RoundedRectangle(cornerRadius: 10))
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(style.line, lineWidth: style.borderWidth))
                } else {
                    ForEach(document.blocks.indices, id: \.self) { index in
                        block(document.blocks[index], first: index == 0)
                    }
                }
            }
        }
        .foregroundStyle(style.ink).textSelection(.enabled).monospacedDigit()
        .environment(\.openURL, OpenURLAction { _ in .discarded })
        .transaction { if reduceMotion { $0.animation = nil } }
    }

    /// The initializer is the literal-string initializer. Only the whitelisted bold
    /// presentation attribute is added; URLs, HTML and image syntax stay ordinary text.
    private func attributed(_ runs: [SafeInlineRun], font: Font = .body, firstColumn: Bool = false) -> AttributedString {
        var result = AttributedString()
        for run in runs {
            var fragment = AttributedString(run.text)
            switch run {
            case .bold:
                fragment.font = font.weight(style.highContrast ? .bold : .semibold)
            case .plain:
                if firstColumn { fragment.font = font.weight(.medium) }
            }
            result.append(fragment)
        }
        return result
    }

    @ViewBuilder private func block(_ block: SafeMarkdownBlock, first: Bool) -> some View {
        switch block {
        case .heading(let level, let runs):
            Text(attributed(runs, font: headingFont(level))).font(headingFont(level)).lineSpacing(3)
                .padding(.top, first ? 0 : (level == 3 ? 4 : 6))
                .accessibilityAddTraits(.isHeader)
        case .paragraph(let runs):
            Text(attributed(runs)).font(.body).lineSpacing(4)
                .fixedSize(horizontal: false, vertical: true)
        case .bulletList(let items):
            VStack(alignment: .leading, spacing: 6) {
                ForEach(items.indices, id: \.self) { index in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("•").frame(width: 12).foregroundStyle(style.secondary).accessibilityHidden(true)
                        Text(attributed(items[index])).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }.font(.body)
        case .orderedList(let items):
            VStack(alignment: .leading, spacing: 6) {
                ForEach(items.indices, id: \.self) { index in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(verbatim: "\(items[index].number).")
                            .monospacedDigit().fontWeight(.medium).foregroundStyle(style.secondary)
                            .frame(minWidth: 22, alignment: .trailing)
                        Text(attributed(items[index].runs)).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }.font(.body)
        case .table(let table): tableView(table)
        case .literalBlock(let text, let reason): literal(text, reason: reason)
        }
    }

    private func headingFont(_ level: Int) -> Font {
        switch level {
        case 1: .system(size: 16, weight: .semibold)
        case 2: .title3.weight(.semibold)
        default: .headline
        }
    }

    @ViewBuilder private func tableView(_ table: SafeMarkdownTable) -> some View {
        let scrolls = table.columnCount >= 5 || (compact && table.columnCount >= 4)
        Group {
            if scrolls {
                ScrollView(.horizontal, showsIndicators: true) { tableGrid(table, fixedColumnBounds: true) }
            } else {
                tableGrid(table, fixedColumnBounds: false).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(style.line, lineWidth: style.borderWidth))
    }

    // One Grid instance is mounted, irrespective of the width/scrolling branch.
    private func tableGrid(_ table: SafeMarkdownTable, fixedColumnBounds: Bool) -> some View {
        Grid(alignment: .topLeading, horizontalSpacing: 0, verticalSpacing: 0) {
            GridRow(alignment: .top) {
                ForEach(0..<table.columnCount, id: \.self) { column in
                    cell(table.headers.indices.contains(column) ? table.headers[column] : [],
                         firstColumn: column == 0, fixedColumnBounds: fixedColumnBounds)
                        .fontWeight(.semibold).accessibilityAddTraits(.isHeader)
                }
            }.background(style.surface)
            ForEach(table.rows.indices, id: \.self) { index in
                Divider().overlay(style.line.opacity(style.highContrast ? 0.85 : 0.6)).gridCellUnsizedAxes(.horizontal)
                GridRow(alignment: .top) {
                    ForEach(0..<table.columnCount, id: \.self) { column in
                        let row = table.rows[index]
                        cell(row.indices.contains(column) ? row[column] : [],
                             firstColumn: column == 0, fixedColumnBounds: fixedColumnBounds)
                            .accessibilityHint(Text(verbatim: table.headers.indices.contains(column)
                                ? table.headers[column].map(\.text).joined() : ""))
                    }
                }.background(style.elevated)
            }
        }.font(.callout).monospacedDigit()
    }

    private func cell(_ runs: [SafeInlineRun], firstColumn: Bool, fixedColumnBounds: Bool) -> some View {
        Text(attributed(runs, font: .callout, firstColumn: firstColumn))
            .frame(minWidth: fixedColumnBounds ? 88 : nil, maxWidth: fixedColumnBounds ? 220 : .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 12).padding(.vertical, 8)
    }

    private func literal(_ text: String, reason: SafeLiteralReason) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if let message = fallbackMessage(reason) {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: reason == .budgetExceeded ? "doc.plaintext" : "tablecells").accessibilityHidden(true)
                    Text(verbatim: message)
                }.font(.caption).foregroundStyle(style.secondary)
                Divider().overlay(style.line)
            }
            if reason == .malformedTable || reason == .oversizedTable {
                ScrollView(.horizontal, showsIndicators: true) {
                    Text(verbatim: text).fixedSize(horizontal: true, vertical: true)
                }
            } else {
                Text(verbatim: text).fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.system(.caption, design: .monospaced)).lineSpacing(3)
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(style.surface, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(style.line, lineWidth: style.borderWidth))
    }

    private func fallbackMessage(_ reason: SafeLiteralReason) -> String? {
        switch reason {
        case .verbatim: nil
        case .malformedTable: "表格格式不完整，已按原文安全展示（内容完整保留）"
        case .oversizedTable: "表格超出结构化排版范围（上限 8 列 / 60 行 / 300 格），已按原文完整展示"
        case .budgetExceeded: "后续内容超出分段排版上限，已按原文完整保留"
        }
    }
}
