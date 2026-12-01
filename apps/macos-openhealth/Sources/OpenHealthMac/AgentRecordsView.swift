import SwiftUI
import OpenHealthMacCore

struct AgentRecordsView: View {
    @Environment(\.palette) private var style
    let model: WorkspaceModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            PageHeader(title: "简报与记录", subtitle: "Personal Agent 写入的本地归档")
            if !model.supportsFamily {
                Card { Text("当前本机服务尚未提供 Personal Agent 归档。") }
            } else {
                Picker("记录类型", selection: Binding(get: { model.recordType }, set: model.setRecordType)) {
                    Text("全部").tag(nil as AgentRecordType?)
                    ForEach(AgentRecordType.allCases) { type in
                        Text(type.label).tag(Optional(type))
                    }
                }.pickerStyle(.segmented).frame(maxWidth: 360)
                HStack(alignment: .top, spacing: 16) {
                    recordList.frame(minWidth: 220, idealWidth: 250, maxWidth: 300)
                    recordDetail
                }
            }
        }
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
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 4) {
                                ForEach(page.items) { record in
                                    recordButton(record)
                                }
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
                Text("\(record.localDate) · \(record.recordType.label)").font(.caption)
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
                        StatusBadge(text: record.recordType.label)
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
                                ForEach(record.payloadJson.keys.sorted(), id: \.self) { key in
                                    if let value = record.payloadJson[key] {
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(verbatim: key).fontWeight(.semibold)
                                            Text(verbatim: value.formattedJSON())
                                        }
                                        .fixedSize(horizontal: false, vertical: true)
                                    }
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
