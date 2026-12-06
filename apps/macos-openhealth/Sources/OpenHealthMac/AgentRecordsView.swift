import SwiftUI
import OpenHealthMacCore

struct AgentRecordsView: View {
    @Environment(\.palette) private var style
    let model: WorkspaceModel
    let compact: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            PageHeader(title: "Agent 协作", subtitle: "Personal Agent 简报、记录与本机记忆")
            if !model.supportsFamily {
                Card { Text("当前本机服务尚未提供 Personal Agent 归档。") }
            } else {
                Picker("Agent 协作", selection: Binding(get: { model.showsPersonalMemory }, set: model.showPersonalMemory)) {
                    Text("简报与记录").tag(false)
                    Text(memoryTabTitle).tag(true)
                }.labelsHidden().pickerStyle(.segmented).frame(maxWidth: 380)
                if model.showsPersonalMemory {
                    PersonalMemoryMarkdownView(model: model, compact: compact)
                } else {
                    AgentDailyScheduleCard(model: model).id(model.selectedMemberId)
                    Picker("记录类型", selection: Binding(get: { model.recordFilter }, set: model.setRecordFilter)) {
                        Text("全部").tag(nil as AgentRecordFilter?)
                        ForEach(AgentRecordFilter.allCases) { filter in
                            Text(filter.rawValue).tag(Optional(filter))
                        }
                    }.labelsHidden().pickerStyle(.segmented).frame(maxWidth: 420)
                    HStack(alignment: .top, spacing: 16) {
                        recordList.frame(minWidth: 220, idealWidth: 250, maxWidth: 300)
                        recordDetail
                    }
                }
            }
        }
    }

    private var memoryTabTitle: String {
        let count = model.pendingMemoryProposalCount
        return count > 0 ? "个人记忆 (Markdown) · \(count)" : "个人记忆 (Markdown)"
    }

    private func category(_ record: AgentRecord) -> String {
        AgentRecordFilter.allCases.first { $0.matches(record) }?.rawValue ?? record.recordType.label
    }

    private var recordList: some View {
        Card(verticalPadding: 14) {
            VStack(alignment: .leading, spacing: 12) {
                if model.isLoading && model.records == nil {
                    LoadingRows()
                } else if let page = model.records {
                    if page.items.isEmpty {
                        Text("暂无符合条件的记录").foregroundStyle(.secondary).padding(.vertical, 12)
                    } else {
                        ScrollViewReader { scroll in
                            ScrollView {
                                LazyVStack(alignment: .leading, spacing: 4) {
                                    ForEach(page.items) { record in
                                        recordButton(record).id(record.id)
                                    }
                                }
                            }.onChange(of: model.selectedRecordId) { _, id in
                                if let id { scroll.scrollTo(id, anchor: .center) }
                            }
                        }.frame(maxHeight: 460)
                    }
                    PageControls(model: model, kind: .records)
                } else {
                    Text("当前本机服务未提供记录查询。").foregroundStyle(.secondary)
                }
            }
        }
    }

    private func recordButton(_ record: AgentRecord) -> some View {
        let selected = model.selectedRecordId == record.id
        return Button {
            model.selectedRecordId = record.id
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: record.title).font(.callout.weight(.medium)).lineLimit(2)
                Text("\(record.localDate) · \(category(record))").font(.caption)
                    .foregroundStyle(selected ? .white.opacity(0.75) : style.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .foregroundStyle(selected ? .white : style.ink)
            .background(selected ? style.selected : .clear, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var recordDetail: some View {
        Card {
            if let record = model.selectedRecord {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 8) {
                        StatusBadge(text: category(record))
                        Text(verbatim: record.localDate).font(.caption).foregroundStyle(.secondary)
                    }
                    Text(verbatim: record.title).font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                    Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 6) {
                        GridRow {
                            Text("记录键").foregroundStyle(.secondary)
                            Text(verbatim: record.recordKey).font(.system(.caption, design: .monospaced))
                        }
                        GridRow {
                            Text("模型声明").foregroundStyle(.secondary)
                            Text(verbatim: record.modelLabel ?? "未声明")
                        }
                    }.font(.caption).textSelection(.enabled)
                    Divider()
                    // Agent text is untrusted. A verbatim Text view creates no links or remote image loads.
                    Text(verbatim: record.summaryMarkdown.isEmpty ? "暂无正文" : record.summaryMarkdown)
                        .lineSpacing(4).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    if !record.payloadJson.isEmpty {
                        Divider()
                        DisclosureGroup("结构化数据") {
                            VStack(alignment: .leading, spacing: 10) {
                                ForEach(model.selectedRecordJSON) { field in
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(verbatim: field.key).fontWeight(.semibold)
                                        Text(verbatim: field.text)
                                    }.fixedSize(horizontal: false, vertical: true)
                                }
                            }.font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled).padding(.top, 10)
                        }
                    }
                }.frame(minHeight: 160, alignment: .topLeading)
            } else {
                Label("选择一条记录阅读", systemImage: "doc.text")
                    .foregroundStyle(.secondary)
                    .frame(minHeight: 160)
            }
        }
    }
}
