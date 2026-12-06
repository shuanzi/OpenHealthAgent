import AppKit
import SwiftUI
import OpenHealthMacCore

struct PersonalMemoryMarkdownView: View {
    @Environment(\.palette) private var style
    @State private var showsChangelog = false
    @State private var confirmation: PendingProposal?
    @State private var fileError: String?
    @State private var profilePage = 1
    @State private var contextPage = 1
    let model: WorkspaceModel
    let compact: Bool

    private let profileSections = [("goals", "目标"), ("lifestyle", "运动与作息画像"),
        ("preferences", "沟通与教练偏好"), ("health_context", "生理情境与非临床背景"), ("guardrails", "长期约束与防线")]
    private let contextSections = [("events", "近期日程与环境变化"), ("mood", "近期主观体感与压力"), ("proposed", "待确认记忆提议")]

    private struct PendingProposal {
        let entry: MemoryEntry
        let action: MemoryProposalAction
        var label: String { action == .accept ? "采纳移入长期画像" : "归档忽略" }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 16 : 20) {
            if let memory = model.personalMemory {
                header(memory)
                if let error = model.memoryError {
                    Label(error.localizedDescription, systemImage: "info.circle").font(.callout)
                }
                if let fileError { Label(fileError, systemImage: "info.circle").font(.callout) }
                if memory.profile?.readOnly == true || memory.activeContext?.readOnly == true {
                    Label("记忆文件格式需要检查。可打开原文件核对 YAML 文件头。", systemImage: "doc.text.magnifyingglass")
                        .font(.callout).foregroundStyle(style.secondary)
                }
                let layout = compact ? AnyLayout(VStackLayout(alignment: .leading, spacing: 16))
                                     : AnyLayout(HStackLayout(alignment: .top, spacing: 20))
                layout {
                    memoryCard(filename: "profile.md", document: memory.profile, order: profileSections)
                    memoryCard(filename: "active_context.md", document: memory.activeContext, order: contextSections)
                }
            } else {
                Card {
                    if model.isLoading { ProgressView("正在读取本机 Markdown 记忆…") }
                    else { Text("当前服务未提供本机 Markdown 记忆。").foregroundStyle(style.secondary) }
                }
            }
        }.confirmationDialog(confirmation?.label ?? "处理记忆提议", isPresented: Binding(
            get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }
        ), titleVisibility: .visible, presenting: confirmation) { pending in
            Button(pending.label) {
                Task { await model.resolveMemoryProposal(pending.entry, action: pending.action) }
            }
            Button("取消", role: .cancel) { confirmation = nil }
        } message: { pending in
            Text(verbatim: pending.entry.fact ?? "此操作将更新当前成员的本机 Markdown 文件。")
        }
    }

    private var canModify: Bool {
        model.canManageFamily && !model.isSubmittingFamilyChange && !model.isLoading
            && model.personalMemory?.canModify == true && model.memoryError?.requiresMemoryReload != true
    }

    private func header(_ memory: PersonalMemoryResponse) -> some View {
        Card(radius: 20) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("本机 Markdown 记忆").font(.headline)
                    Spacer()
                    if model.pendingMemoryProposalCount > 0 { StatusBadge(text: "\(model.pendingMemoryProposalCount) 项待确认", tone: .info) }
                }
                Text(verbatim: memory.diskPath ?? "目录未提供")
                    .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                Text("revision · 画像 \(memory.profile?.frontmatter?.revision.map(String.init) ?? "—") / 上下文 \(memory.activeContext?.frontmatter?.revision.map(String.init) ?? "—")  ·  etag \(memory.etag.map { String($0.prefix(8)) } ?? "—")")
                    .font(.system(.caption, design: .monospaced)).foregroundStyle(style.secondary)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { fileButtons(memory); refreshButton }
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) { fileButtons(memory) }
                        refreshButton
                    }
                }
                HStack {
                    Toggle("显示待整理的过期项", isOn: Binding(get: { model.memoryIncludesExpired }, set: model.setMemoryIncludesExpired))
                        .toggleStyle(.checkbox).disabled(model.isLoading || model.isSubmittingFamilyChange)
                    Spacer()
                    if let count = memory.expiredPendingCount {
                        Text("\(count) 项待整理").font(.caption).foregroundStyle(style.secondary)
                    }
                    Button("整理过期项") { Task { await model.compactMemory() } }
                        .disabled(!canModify || (memory.expiredPendingCount ?? 0) == 0)
                }
                if !model.canManageFamily {
                    Text("采纳、归档及整理需要本机管理授权。").font(.caption).foregroundStyle(style.secondary)
                }
            }.monospacedDigit()
        }
    }

    @ViewBuilder private func fileButtons(_ memory: PersonalMemoryResponse) -> some View {
        let directory = memory.diskPath.flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0, isDirectory: true) : nil }
        Button("在 Finder 中显示") {
            if let directory { NSWorkspace.shared.activateFileViewerSelecting([directory]) }
        }.disabled(directory == nil)
        Menu("用编辑器打开") {
            Button("profile.md") { open("profile.md", in: directory) }
            Button("active_context.md") { open("active_context.md", in: directory) }
        }.disabled(directory == nil)
        Button("查看变更日志") { showsChangelog = true }
            .popover(isPresented: $showsChangelog) {
                VStack(alignment: .leading, spacing: 12) {
                    Text("changelog.md").font(.headline)
                    if let lines = memory.changelogPreview, !lines.isEmpty {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 8) {
                                ForEach(Array(lines.reversed().enumerated()), id: \.offset) { _, line in
                                    Text(verbatim: line).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }.font(.system(.caption, design: .monospaced))
                        }.frame(maxHeight: 260)
                    } else { Text("暂无变更记录。").font(.callout).foregroundStyle(style.secondary) }
                }.padding(20).frame(width: 440)
            }
    }

    private var refreshButton: some View {
        Button("刷新记忆") { model.requestRefresh() }.disabled(model.isLoading || model.isSubmittingFamilyChange)
    }

    private func open(_ file: String, in directory: URL?) {
        guard let directory else { return }
        fileError = NSWorkspace.shared.open(directory.appendingPathComponent(file)) ? nil : "无法打开 \(file)。可在 Finder 中检查该文件。"
    }

    private func memoryCard(filename: String, document: MemoryDocument?, order: [(String, String)]) -> some View {
        let isProfile = filename == "profile.md"
        let rows = isProfile ? model.memoryPresentation.profile : model.memoryPresentation.context
        let page = LocalPage(rows, page: isProfile ? profilePage : contextPage, size: 20)
        let move: (Int) -> Void = { if isProfile { profilePage = $0 } else { contextPage = $0 } }
        return Card {
            VStack(alignment: .leading, spacing: 14) {
                Text(verbatim: filename).font(.system(.headline, design: .monospaced))
                LocalPageControls(page: page, move: move)
                if page.items.isEmpty { Text("暂无条目").font(.caption).foregroundStyle(style.tertiary) }
                ForEach(Array(page.items.enumerated()), id: \.element.id) { index, item in
                    if index == 0 || page.items[index - 1].section != item.section {
                        Text(verbatim: order.first { $0.0 == item.section }?.1 ?? (item.section == "unsectioned" ? "未归类条目" : item.section))
                            .font(.subheadline.weight(.semibold))
                    }
                    entryRow(item)
                }
                LocalPageControls(page: page, move: move)
                if let raw = document?.rawText, !raw.isEmpty {
                    DisclosureGroup("查看原文") {
                        ScrollView {
                            Text(verbatim: raw).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                        }.frame(maxHeight: 260)
                    }
                }
                if let blocks = document?.rawUserBlocks, !blocks.isEmpty {
                    DisclosureGroup("手写段落 · 整理时保留") {
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 8) {
                                ForEach(Array(blocks.enumerated()), id: \.offset) { _, text in
                                    Text(verbatim: text).font(.callout).textSelection(.enabled)
                                }
                            }.padding(.top, 8)
                        }.frame(maxHeight: 260)
                    }
                }
            }.monospacedDigit()
        }
    }

    private func entryRow(_ item: MemoryEntryPresentation) -> some View {
        let entry = item.entry
        let expires = entry.expiresAt
        let expired = item.expired
        let isProposal = item.isProposal
        return VStack(alignment: .leading, spacing: 7) {
            Text(verbatim: entry.fact ?? "—").font(.callout).textSelection(.enabled)
            HStack(spacing: 5) {
                if isProposal { StatusBadge(text: "待确认", tone: .info) }
                if let expires {
                    StatusBadge(text: expired ? "已过期 · \(expires)" : "有效至 \(expires)",
                                tone: item.expiresSoon ? .warning : .neutral)
                }
            }
            if isProposal && !expired && model.canManageFamily {
                ViewThatFits(in: .horizontal) {
                    HStack { proposalButtons(entry) }
                    VStack(alignment: .leading) { proposalButtons(entry) }
                }.disabled(!canModify)
            }
        }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
            .background(style.surface, in: RoundedRectangle(cornerRadius: 8))
    }

    @ViewBuilder private func proposalButtons(_ entry: MemoryEntry) -> some View {
        Button("采纳移入长期画像") { confirmation = PendingProposal(entry: entry, action: .accept) }
        Button("归档忽略") { confirmation = PendingProposal(entry: entry, action: .dismiss) }
    }
}
