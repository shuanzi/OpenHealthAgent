import SwiftUI
import OpenHealthMacCore

struct SetupChecklistCard: View {
    let model: WorkspaceModel
    let bootstrap: LocalBootstrapController
    @AppStorage private var dismissed: Bool
    @State private var preset = AgentSetupPreset.dailyBrief
    @State private var issuedToken: FamilyAgentTokenIssue?
    @State private var isIssuing = false
    @State private var tokenError: DesktopAdminError?

    init(model: WorkspaceModel, bootstrap: LocalBootstrapController) {
        self.model = model
        self.bootstrap = bootstrap
        let warehouseKey = model.members.first(where: \.isPrimary)?.id ?? "legacy"
        _dismissed = AppStorage(wrappedValue: false, "oha.setupChecklistDismissed.\(warehouseKey)")
    }

    var body: some View {
        let state = model.setupChecklist
        let complete = state.isComplete && issuedToken == nil
        Group {
            if !dismissed && !complete {
                Card(secondary: true) {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Text("开箱清单").font(.headline).accessibilityAddTraits(.isHeader)
                            Spacer()
                            Button("收起开箱指引") { dismissed = true; issuedToken = nil }.buttonStyle(.link)
                        }
                        step("本机仓库与云端中转就绪", done: state.runtimeAndRelayReady) {
                            HStack {
                                if !state.runtimeAndRelayReady {
                                    Button("验证云端中转") { Task { await model.verifyRelayConnection() } }
                                        .disabled(!model.canManageFamily || model.isVerifyingRelay)
                                }
                                if model.supportsFamily {
                                    RelaySetupCopyButton(bootstrap: bootstrap)
                                }
                            }
                            RelayVerificationStatusView(model: model)
                        }
                        step("扫码绑定首台 iPhone", done: state.hasAnyActiveDevice) {
                            if !state.hasAnyActiveDevice {
                                Button("去生成配对码") { model.openFamilyControl(.pairing) }
                                    .disabled(model.isSubmittingFamilyChange)
                            }
                        }
                        step("首笔健康数据自动入库", done: state.hasIngestedData) {
                            if !state.hasIngestedData {
                                Text(state.hasAnyActiveDevice ? "在当前成员的 iPhone 上同步，入库后会自动刷新。" : "绑定 iPhone 后，工作台会自动检测首笔数据。")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        step("配置常驻 Personal Agent", done: state.hasAnyAgentToken || issuedToken != nil) {
                            if let issuedToken {
                                AgentCredentialActions(token: issuedToken) { self.issuedToken = nil }
                            } else if !state.hasAnyAgentToken {
                                ViewThatFits(in: .horizontal) {
                                    HStack { agentPresets }
                                    VStack(alignment: .leading) { agentPresets }
                                }
                                if let tokenError {
                                    Label(tokenError.localizedDescription, systemImage: "exclamationmark.circle").font(.caption)
                                }
                            }
                        }
                    }
                }
            }
        }.onChange(of: complete, initial: true) { _, done in
            if done { dismissed = true }
        }
    }

    @ViewBuilder private var agentPresets: some View {
        Picker("Agent 场景", selection: $preset) {
            ForEach(AgentSetupPreset.allCases) { item in
                Text("\(item.rawValue)（\(item.details)）").tag(item)
            }
        }.labelsHidden().fixedSize().disabled(isIssuing)
        Button(isIssuing ? "正在签发…" : "签发凭证") { issue() }
            .disabled(!model.canManageFamily || model.isSubmittingFamilyChange)
        Button("前往凭证管理") { model.openFamilyControl(.agent) }
            .disabled(model.isSubmittingFamilyChange)
    }

    private func step<Actions: View>(_ title: String, done: Bool, @ViewBuilder actions: () -> Actions) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: done ? "checkmark.circle.fill" : "circle")
                .frame(width: 17).foregroundStyle(done ? Color.green : Color.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(.callout.weight(.semibold))
                    .accessibilityValue(done ? "已完成" : "待完成")
                actions()
            }
        }
    }

    private func issue() {
        guard let member = model.selectedMember, model.beginFamilyChange() else { return }
        let action = preset.issueAction(memberId: member.id)
        isIssuing = true
        tokenError = nil
        Task {
            defer { isIssuing = false; model.endFamilyChange() }
            do {
                issuedToken = try await model.managementClient().send(FamilyAgentTokenIssue.self, action)
                model.requestRefresh()
            } catch {
                tokenError = error as? DesktopAdminError ?? .invalidResponse
            }
        }
    }

}

struct RelaySetupCopyButton: View {
    let bootstrap: LocalBootstrapController
    @State private var status: String?

    var body: some View {
        if let export = bootstrap.relaySetupExport {
            VStack(alignment: .leading, spacing: 4) {
                Button(export.copyTitle) { copyRelay(export) }
                if let status { Text(status).font(.caption).foregroundStyle(.secondary) }
            }
        }
    }

    private func copyRelay(_ export: RelaySetupExport) {
        let publicBindings = export == .publicBindings
        do {
            copySensitive(try bootstrap.relayExport(publicBindings: publicBindings))
            status = publicBindings ? "已复制公钥绑定。" : "已复制云端配置。"
        } catch { status = LocalBootstrapError.relayExportUnavailable.localizedDescription }
    }
}

struct AgentCredentialActions: View {
    let token: FamilyAgentTokenIssue
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("请先保存 Token，再填入 MCP 或 CLI 配置。关闭此面板后将无法再次查看 Token。")
                .font(.caption).foregroundStyle(.secondary)
            ViewThatFits(in: .horizontal) {
                HStack { buttons }
                VStack(alignment: .leading) { buttons }
            }
        }
    }

    @ViewBuilder private var buttons: some View {
        Button("复制 Token") { copySensitive(token.token) }
        Button("复制 MCP 配置") { copySensitive(JSONValue.object(token.mcpConfig).formattedJSON()) }
        if let environment = token.cliEnvironment {
            Button("复制 CLI 环境变量") { copySensitive(environment) }
        }
        Button("关闭凭证", action: dismiss)
    }
}
