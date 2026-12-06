import SwiftUI
import OpenHealthMacCore

struct AgentDailyScheduleCard: View {
    let model: WorkspaceModel
    @State private var expanded = false
    @State private var slot: AgentScheduleSlot = .morningOutlook
    @State private var confirmsRun = false

    var body: some View {
        Card {
            DisclosureGroup(isExpanded: $expanded) {
                VStack(alignment: .leading, spacing: 14) {
                    if model.agentScheduleLoading && model.agentSchedule == nil {
                        ProgressView("正在读取每日协作任务…")
                    }
                    if model.agentScheduleDraft != nil {
                        configuration
                        Divider()
                        actions
                        if let preview = model.agentSchedulePreview { previewDetails(preview) }
                        if let result = model.agentScheduleRunResponse {
                            Text("试运行已入队（202），占用今日名额；后台将异步投递，尚不代表 Hermes 已受理。\n\(result.runs.map { $0.scheduleSlot.label }.joined(separator: "、"))")
                                .font(.callout)
                        }
                        recentRuns
                    } else if model.agentScheduleUnavailable {
                        Text("当前后台服务暂未支持每日协作任务").foregroundStyle(.secondary)
                    }
                    if let message = model.agentScheduleError {
                        Label(message, systemImage: "exclamationmark.circle").font(.callout)
                    }
                    if let conflict = model.agentScheduleRunConflict, let recordID = conflict.recordId,
                       let slot = conflict.scheduleSlot, let date = conflict.localDate {
                        archiveButton(recordID: recordID, slot: slot, date: date)
                    }
                    if let notice = model.agentScheduleRecordNotice { Text(notice).font(.caption) }
                }.padding(.top, 12)
            } label: {
                VStack(alignment: .leading, spacing: 6) {
                    Label("每日协作任务 · \(model.selectedMember?.displayName ?? "当前成员")", systemImage: "calendar.badge.clock")
                        .font(.headline).accessibilityAddTraits(.isHeader)
                    Text(summary).font(.caption).foregroundStyle(.secondary)
                    if let timezone = model.agentSchedule?.timezone {
                        Text("按仓库时区（\(timezone)）").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .alert("显式试运行并投递", isPresented: $confirmsRun) {
            Button("取消", role: .cancel) {}
            Button("确认真实投递") { Task { await model.runAgentSchedule(slot: slot) } }
        } message: {
            Text(AgentScheduleText.runConfirmation(slot: slot, config: model.agentSchedule?.schedule ?? AgentScheduleConfig()))
        }
        .onDisappear { model.cancelAgentScheduleOperations() }
    }

    private var summary: String {
        guard let snapshot = model.agentSchedule else {
            return model.agentScheduleUnavailable ? "当前后台服务暂未支持每日协作任务" : "正在读取当前成员配置"
        }
        let config = snapshot.schedule
        let morning = config.morningEnabled ? "晨 \(config.morningStartLocal)–\(config.morningEndLocal)" : "晨间关闭"
        let evening = config.eveningEnabled ? "晚 \(config.eveningStartLocal)–\(config.eveningEndLocal)" : "晚间关闭"
        let weekly = config.weeklyMondayEnabled ? (config.morningEnabled ? "周一合并周复盘" : "周一 09:00–11:00 周复盘") : "周复盘关闭"
        let recent = snapshot.recentRuns.first.map { " · 最近：\($0.deliveryState.label)" } ?? " · 尚无执行记录"
        return "\(config.enabled ? "已启用" : "已关闭") · \(morning) · \(evening) · \(weekly)\(recent)"
    }

    private func binding<Value>(_ keyPath: WritableKeyPath<AgentScheduleConfig, Value>) -> Binding<Value> {
        Binding(get: { (model.agentScheduleDraft ?? AgentScheduleConfig())[keyPath: keyPath] },
                set: { model.agentScheduleDraft?[keyPath: keyPath] = $0 })
    }

    private var configuration: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle("启用每日协作任务", isOn: binding(\.enabled))
            Text("关闭总开关仍保留下面的时段、子开关与目标，便于预配。保存本身不投递任务。")
                .font(.caption).foregroundStyle(.secondary)
            timeSlot(title: "晨间展望", enabled: \.morningEnabled, start: \.morningStartLocal,
                     end: \.morningEndLocal, cutoff: \.morningLateCutoffLocal)
            timeSlot(title: "晚间复盘", enabled: \.eveningEnabled, start: \.eveningStartLocal,
                     end: \.eveningEndLocal, cutoff: \.eveningLateCutoffLocal)
            Toggle("周一晨间合并周复盘", isOn: binding(\.weeklyMondayEnabled))
            Text("晨间开启时，周一合并同时占用晨间展望与周复盘两个槽位名额，通过单次投递触达；晨间关闭时，周复盘独立在周一 09:00–11:00 触发。")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Text("静默时段")
                timeField("静默开始", \.quietStartLocal)
                Text("至")
                timeField("静默结束", \.quietEndLocal)
            }
            Text("静默优先。Mac 休眠或关机不保证准点，超窗与静默期不补发。业务窗须满足开始 < 截止 < 最迟补触（HH:MM）。")
                .font(.caption).foregroundStyle(.secondary)
            Picker("缺数据处理", selection: binding(\.missingDataAction)) {
                Text("不打扰（默认）").tag(AgentScheduleMissingDataAction.silent)
                Text("截止时提醒一次（占用当日名额）").tag(AgentScheduleMissingDataAction.remindOnce)
            }.pickerStyle(.radioGroup)
            webhookPicker
            Button("保存配置") { Task { await model.saveAgentSchedule() } }
                .disabled(!model.canManageFamily || model.agentScheduleBusy || model.isSubmittingFamilyChange)
            if !model.canManageFamily { Text("当前为只读访问，可查看配置、执行状态与只读检查。").font(.caption) }
        }.disabled(model.agentScheduleBusy || !model.canManageFamily)
    }

    private func timeSlot(title: String, enabled: WritableKeyPath<AgentScheduleConfig, Bool>,
                          start: WritableKeyPath<AgentScheduleConfig, String>,
                          end: WritableKeyPath<AgentScheduleConfig, String>,
                          cutoff: WritableKeyPath<AgentScheduleConfig, String>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(title, isOn: binding(enabled))
            HStack {
                Text("开始")
                timeField("\(title)开始", start)
                Text("截止")
                timeField("\(title)截止", end)
                Text("最迟补触")
                timeField("\(title)最迟补触", cutoff)
            }.font(.callout)
        }
    }

    private func timeField(_ label: String, _ path: WritableKeyPath<AgentScheduleConfig, String>) -> some View {
        TextField(label, text: binding(path)).frame(width: 70).textFieldStyle(.roundedBorder)
            .accessibilityLabel(label)
    }

    private var webhookPicker: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("目标签名 Webhook", selection: Binding(get: { model.agentScheduleDraft?.webhookId ?? "" },
                set: { model.agentScheduleDraft?.webhookId = $0.isEmpty ? nil : $0 })) {
                Text("尚未选择").tag("")
                ForEach(model.agentSchedule?.availableWebhooks ?? []) { hook in
                    let missing = hook.missingEvents(for: model.agentScheduleDraft ?? AgentScheduleConfig())
                    Text("\(hook.label)\(missing.isEmpty ? "" : "（缺少事件）")").tag(hook.id)
                }
                if let id = model.agentScheduleDraft?.webhookId,
                   model.agentSchedule?.availableWebhooks.contains(where: { $0.id == id }) != true {
                    Text("已保存目标不可用").tag(id)
                }
            }
            if let hook = model.agentSchedule?.availableWebhooks.first(where: { $0.id == model.agentScheduleDraft?.webhookId }) {
                Text(verbatim: hook.targetUrl).font(.caption).textSelection(.enabled)
                let missing = hook.missingEvents(for: model.agentScheduleDraft ?? AgentScheduleConfig())
                if !missing.isEmpty {
                    Text("缺少：\(missing.map(AgentScheduleText.event).joined(separator: "、"))").font(.caption)
                }
            }
            let hasCompatible = model.agentSchedule?.availableWebhooks.contains {
                $0.missingEvents(for: model.agentScheduleDraft ?? AgentScheduleConfig()).isEmpty
            } == true
            if !hasCompatible {
                Text("没有兼容目标。请在 ⌘9 配置同成员、已启用 HMAC 签名且包含所需事件的 Webhook。")
                    .font(.caption)
            }
        }
    }

    private var actions: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("检查与试运行槽位", selection: $slot) {
                ForEach(AgentScheduleSlot.allCases) { Text($0.label).tag($0) }
            }.frame(maxWidth: 340)
            HStack {
                Button("只读检查现在是否会触发") { Task { await model.previewAgentSchedule(slot: slot) } }
                    .disabled(model.agentScheduleBusy || model.agentScheduleHasUnsavedChanges)
                Button("显式试运行并投递…") { confirmsRun = true }
                    .disabled(!model.canManageFamily || model.agentScheduleBusy || model.isSubmittingFamilyChange || model.agentScheduleHasUnsavedChanges)
                if model.agentScheduleBusy { ProgressView().controlSize(.small) }
            }
            Text("只读检查不占名额、不发 Webhook；按已保存配置判断当前时刻，不绕过时间窗。")
                .font(.caption).foregroundStyle(.secondary)
            Button("前往 ⌘9 家庭与管控修复 Webhook") { model.openFamilyControl(.webhooks) }
            if model.agentScheduleHasUnsavedChanges {
                Text("预览基于已保存配置，请先保存。保存前不能显式试运行。").font(.caption).foregroundStyle(.orange)
            }
        }
    }

    private func previewDetails(_ preview: AgentSchedulePreview) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("\(preview.slot.label) · \(preview.localDate) · \(preview.timezone)").font(.callout.weight(.medium))
            Text(preview.wouldTrigger ? "现在会触发（仅检查，未投递）" : "现在不会触发")
            Text(AgentScheduleText.reason(preview.reason))
            Text("预计事件：\(preview.plannedEventTypes.isEmpty ? "无" : preview.plannedEventTypes.map(AgentScheduleText.event).joined(separator: "、"))")
            ForEach(preview.dataReadiness.rows, id: \.0) { row in
                Label("\(row.0)：\(row.1 ? "是" : "否")", systemImage: row.1 ? "checkmark.circle" : "minus.circle")
            }
        }.font(.caption).padding(10).background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
    }

    private var recentRuns: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("最近执行（最多 14 条）").font(.headline)
            if model.agentSchedule?.recentRuns.isEmpty != false {
                Text("尚无执行记录").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(Array((model.agentSchedule?.recentRuns ?? []).prefix(14))) { run in
                Divider()
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(run.localDate) · \(run.scheduleSlot.label) · \(run.deliveryState.label)").fontWeight(.medium)
                    Text(run.reasonLabel)
                    Text("\(run.httpStatus.map { "HTTP \($0) · " } ?? "")更新 \(DesktopDisplay.localTime(run.updatedAt))")
                        .foregroundStyle(.secondary)
                    if let id = run.recordId { archiveButton(recordID: id, slot: run.scheduleSlot, date: run.localDate) }
                }.font(.caption)
            }
        }
    }

    private func archiveButton(recordID: String, slot: AgentScheduleSlot, date: String) -> some View {
        Button("查看归档") { Task { await model.viewAgentScheduleArchive(recordID: recordID, slot: slot, localDate: date) } }
            .disabled(model.agentScheduleBusy)
    }
}
