import AppKit
import SwiftUI
import OpenHealthMacCore

struct FamilyControlView: View {
    let model: WorkspaceModel
    @State private var memberForm: MemberForm?
    @State private var operationInProgress = false
    @State private var message: String?
    @State private var managementError: DesktopAdminError?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            PageHeader(title: "家庭与管控", subtitle: "管理家庭成员、同步设备与 Personal Agent 授权")
            if !model.supportsFamily {
                Card { Text("当前本机服务尚未提供家庭管理。") }
            } else {
                if !model.canManageFamily {
                    Card(secondary: true) {
                        VStack(alignment: .leading, spacing: 6) {
                            Label(model.adminConfigurationError?.localizedDescription ?? "尚未配置本机管理凭据。",
                                  systemImage: "lock.shield")
                            Text("可继续浏览成员状态。签发本机管理凭据后点击刷新。").font(.caption)
                            Text("python -m health_server.mac_admin --config <运行时配置> desktop-admin-token issue --output ~/OpenHealthAgentPersonal/setup/desktop-admin.json")
                                .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                        }
                    }
                }
                if let managementError {
                    Label(managementError.localizedDescription, systemImage: "exclamationmark.circle").font(.callout)
                } else if let message {
                    Label(message, systemImage: "info.circle").font(.callout)
                }
                membersCard
                if let member = model.selectedMember {
                    MemberResourceControls(model: model, member: member).id(member.id)
                }
            }
        }.sheet(item: $memberForm) { form in
            MemberEditor(form: form, busy: operationInProgress, error: managementError) { name, slug in
                saveMember(form, name: name, slug: slug)
            }
        }
    }

    private var membersCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("家庭成员").font(.headline).accessibilityAddTraits(.isHeader)
                    Spacer()
                    Button("添加成员") { openForm(.create) }.disabled(!model.canManageFamily || model.isSubmittingFamilyChange)
                }
                ForEach(model.familyDirectory) { member in
                    HStack(alignment: .top, spacing: 10) {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(verbatim: member.displayName).fontWeight(.medium)
                                if member.isPrimary { StatusBadge(text: "机主") }
                                if model.selectedMemberId == member.id { StatusBadge(text: "当前查看", tone: .info) }
                                if member.deleting { StatusBadge(text: "待完成远端清理", tone: .info) }
                            }
                            if !member.deleting {
                                Text("\(member.slug) · \(member.deviceCount) 台设备 · \(member.agentTokenCount) 个凭证 · \(webhookStatus(member.webhookStatus))")
                                Text("最近入库 \(member.lastIngestedAt.map { DesktopDisplay.localTime($0) } ?? "尚未入库")")
                            }
                        }.font(.callout)
                        Spacer()
                        if member.deleting {
                            Button("重试完成删除") { saveMember(.delete(member), name: "", slug: member.slug) }
                                .disabled(!model.canManageFamily || model.isSubmittingFamilyChange)
                        } else {
                            if model.selectedMemberId != member.id {
                                Button("查看") { model.selectMember(member.id) }.disabled(model.isSubmittingFamilyChange)
                            }
                            Menu("管理") {
                                Button("重命名") { openForm(.rename(member)) }
                                if !member.isPrimary {
                                    Button("删除成员…", role: .destructive) { openForm(.delete(member)) }
                                }
                            }.fixedSize().disabled(!model.canManageFamily || model.isSubmittingFamilyChange)
                        }
                    }.padding(.vertical, 4)
                    if member.id != model.familyDirectory.last?.id { Divider() }
                }
            }
        }
    }

    private func webhookStatus(_ status: String) -> String {
        switch status {
        case "enabled": "Webhook 已启用"
        case "delivery_failed": "Webhook 投递失败"
        default: "Webhook 未启用"
        }
    }

    private func openForm(_ form: MemberForm) {
        managementError = nil
        message = nil
        memberForm = form
    }

    private func saveMember(_ form: MemberForm, name: String, slug: String) {
        guard model.beginFamilyChange() else { return }
        operationInProgress = true
        managementError = nil
        message = nil
        Task {
            defer { operationInProgress = false; model.endFamilyChange() }
            do {
                let client = try model.managementClient()
                switch form {
                case .create:
                    _ = try await client.send(FamilyMember.self, .createMember(slug: slug, displayName: name))
                    message = "成员已添加。"
                case .rename(let member):
                    _ = try await client.send(FamilyMember.self, .renameMember(memberId: member.id, displayName: name))
                    message = "成员已重命名。"
                case .delete(let member):
                    let status = try await client.submit(.deleteMember(memberId: member.id, confirmSlug: slug))
                    message = status == 202 ? "删除已受理，正在等待远端设备撤销。" : "成员及关联数据已删除。"
                }
                memberForm = nil
                model.requestRefresh()
            } catch {
                managementError = error as? DesktopAdminError ?? .invalidResponse
            }
        }
    }
}

private enum MemberForm: Identifiable {
    case create, rename(FamilyMember), delete(FamilyMember)
    var id: String {
        switch self {
        case .create: "create"
        case .rename(let member): "rename-\(member.id)"
        case .delete(let member): "delete-\(member.id)"
        }
    }
}

private struct MemberEditor: View {
    @Environment(\.dismiss) private var dismiss
    let form: MemberForm
    let busy: Bool
    let error: DesktopAdminError?
    let save: (String, String) -> Void
    @State private var name = ""
    @State private var slug = ""

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var valid: Bool {
        switch form {
        case .create: validName(trimmedName) && FamilyMember.isValidSlug(slug)
        case .rename: validName(trimmedName)
        case .delete(let member): slug == member.slug
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            switch form {
            case .create:
                Text("添加家庭成员").font(.title2.weight(.semibold))
                TextField("显示名称", text: $name)
                TextField("成员标识", text: $slug)
                Text("成员标识为 1–32 位小写字母、数字或连字符，以字母或数字开头和结尾。")
                    .font(.caption).foregroundStyle(.secondary)
            case .rename(let member):
                Text("重命名 \(member.displayName)").font(.title2.weight(.semibold))
                TextField("新显示名称", text: $name)
            case .delete(let member):
                Text("删除 \(member.displayName)？").font(.title2.weight(.semibold))
                Text("将停止该成员的入库，撤销 \(member.deviceCount) 台已绑定设备和 \(member.agentTokenCount) 个 Agent 凭证，停用 Webhook。设备撤销完成后，将删除健康数据及 Agent 归档。")
                Text("输入成员标识 \(member.slug) 以确认删除。")
                TextField("成员标识", text: $slug)
            }
            if let error { Text(error.localizedDescription).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction).disabled(busy)
                if case .delete = form {
                    Button("删除成员", role: .destructive) { save(trimmedName, slug) }.disabled(!valid || busy)
                } else {
                    Button("保存") { save(trimmedName, slug) }.keyboardShortcut(.defaultAction).disabled(!valid || busy)
                }
            }
        }
        .padding(24).frame(width: 460).interactiveDismissDisabled(busy)
        .onAppear {
            if case .rename(let member) = form { name = member.displayName }
        }
    }
}

private struct MemberResourceControls: View {
    let model: WorkspaceModel
    let member: FamilyMember
    @State private var busy = false
    @State private var visible = false
    @State private var message: String?
    @State private var managementError: DesktopAdminError?
    @State private var deviceName = ""
    @State private var invitation: FamilyPairingInvitation?
    @State private var qrImage: CGImage?
    @State private var responseText = ""
    @State private var confirmationCode = ""
    @State private var tokenLabel = ""
    @State private var allowL3 = false
    @State private var writeRecords = false
    @State private var issuedToken: FamilyAgentTokenIssue?
    @State private var webhookLabel = ""
    @State private var webhookURL = ""
    @State private var webhookDelay = 60
    @State private var webhookEvents: Set<FamilyWebhookEvent> = [.dailySyncUpdated]
    @State private var webhookEnabled = false
    @State private var webhookSign = false
    @State private var webhookSecret: String?

    private var details: FamilyMemberDetails { model.memberDetails ?? .empty }
    private var canEdit: Bool { model.canManageFamily && !model.isSubmittingFamilyChange }
    private var isCurrent: Bool { visible && model.section == .familyControl && model.selectedMemberId == member.id }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if busy {
                ProgressView("正在提交本机管理请求…").controlSize(.small)
            }
            if let managementError {
                Label(managementError.localizedDescription, systemImage: "exclamationmark.circle").font(.callout)
            } else if let message {
                Label(message, systemImage: "info.circle").font(.callout)
            }
            if model.memberDetailsUnavailable {
                Text("本机服务未提供设备、凭证和 Webhook 明细。").font(.caption).foregroundStyle(.secondary)
            }
            pairingCard
            tokenCard
            webhookCard
        }
        .onAppear { visible = true }
        .onDisappear {
            visible = false
            invitation = nil
            qrImage = nil
            responseText = ""
            confirmationCode = ""
            issuedToken = nil
            webhookSecret = nil
        }
    }

    private var pairingCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 12) {
                Label("扫码绑定手机", systemImage: "qrcode.viewfinder").font(.headline).accessibilityAddTraits(.isHeader)
                Text("为 \(member.displayName) 绑定 HealthBridge 设备。").font(.callout).foregroundStyle(.secondary)
                if model.canManageFamily {
                    if let invitation, let qrImage {
                        invitationControls(invitation, image: qrImage)
                    } else {
                        HStack {
                            TextField("设备名称", text: $deviceName)
                            Button("生成邀请") { createInvite() }.disabled(!canEdit || !validName(trimmed(deviceName)))
                        }
                    }
                }
                ForEach(details.devices) { device in
                    Divider()
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: device.displayName).fontWeight(.medium)
                            Text("绑定时间 \(DesktopDisplay.localTime(device.createdAt))").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        let status = device.syncStatus
                        StatusBadge(text: status?.label ?? "未知设备状态",
                                    tone: status?.canRetry == true ? .warning : status == .active ? .healthy : .neutral)
                        if let label = device.retryLabel {
                            Button(label) { retryDevice(device) }.disabled(!canEdit)
                        }
                        if device.canRevoke {
                            Button("撤销配对", role: .destructive) { revokeDevice(device) }.disabled(!canEdit)
                        } else if status == .revoked {
                            Button("重新配对") { createInvite(for: device) }
                                .disabled(!canEdit || !device.canRePair(with: invitation))
                        }
                    }
                }
            }
        }
    }

    private func invitationControls(_ invite: FamilyPairingInvitation, image: CGImage) -> some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let expires = max(0, Int(ceil(invite.expiresAt.timeIntervalSince(context.date))))
            let response = try? invite.deviceResponse(from: responseText)
            HStack(alignment: .top, spacing: 14) {
                VStack(alignment: .leading, spacing: 8) {
                    if expires > 0 {
                        Image(decorative: image, scale: 1).interpolation(.none).resizable()
                            .scaledToFit().frame(width: 260, height: 260).accessibilityLabel("配对邀请二维码 A")
                        Text("邀请剩余 \(expires / 60):\(String(format: "%02d", expires % 60))")
                            .font(.caption).monospacedDigit()
                        Button("复制邀请 JSON") {
                            if let data = try? invite.qrData() { copySensitive(String(decoding: data, as: UTF8.self)) }
                        }.disabled(!canEdit)
                    } else {
                        StatusBadge(text: "邀请已过期", tone: .warning)
                    }
                    Button("关闭邀请") { clearInvite() }.disabled(busy)
                }
                if expires > 0 {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("用手机扫描邀请，粘贴手机生成的完整回码。").font(.callout)
                        TextEditor(text: $responseText).font(.system(.caption, design: .monospaced))
                            .frame(height: 95).border(.secondary.opacity(0.35))
                            .accessibilityLabel("手机回码 JSON")
                            .disabled(busy)
                        if let response {
                            Text("Mac 短码 \(response.confirmationCode)").font(.headline).monospacedDigit()
                        } else if !responseText.isEmpty {
                            Text("回码无效或与当前邀请不符。").font(.caption).foregroundStyle(.secondary)
                        }
                        TextField("输入手机上显示的 6 位短码", text: $confirmationCode).disabled(busy)
                        Button("核对短码并提交") {
                            if let response { confirmInvite(response) }
                        }
                        .disabled(!canEdit || response?.confirmationCode != confirmationCode
                                  || !FamilyDeviceResponse.isValidCode(confirmationCode))
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private func createInvite(for device: FamilyDevice? = nil) {
        let name = device?.displayName ?? trimmed(deviceName)
        perform { client in
            let result = try await client.createPairingInvitation(memberId: member.id, deviceDisplayName: name,
                                                                  deviceId: device?.id)
            guard isCurrent else { return }
            qrImage = try result.invite.qrImage()
            invitation = result.invite
        }
    }

    private func confirmInvite(_ response: FamilyDeviceResponse) {
        let code = confirmationCode
        perform { client in
            defer { model.requestRefresh() }
            let result = try await client.send(FamilyPairingResult.self,
                                               .enroll(memberId: member.id, deviceResponse: response, confirmationCode: code))
            if isCurrent {
                showPairingResult(result)
                clearInvite()
            }
        }
    }

    private func clearInvite() {
        invitation = nil
        qrImage = nil
        responseText = ""
        confirmationCode = ""
    }

    private func revokeDevice(_ device: FamilyDevice) {
        perform { client in
            defer { model.requestRefresh() }
            let result = try await client.send(FamilyPairingResult.self, .revokeDevice(deviceId: device.id,
                                                                                       pairingEpoch: device.pairingEpoch))
            if isCurrent { showPairingResult(result) }
        }
    }

    private func retryDevice(_ device: FamilyDevice) {
        perform { client in
            defer { model.requestRefresh() }
            let result = try await client.retryPairing(deviceId: device.id, pairingEpoch: device.pairingEpoch)
            if isCurrent { showPairingResult(result) }
        }
    }

    private func showPairingResult(_ result: FamilyPairingStatusResponse) {
        message = switch result.status {
        case .active: "设备已激活，可以在手机上开始同步。"
        case .pending: "已提交，确认进度见设备列表。"
        case .revoked: "设备配对已撤销。"
        case .syncFailed: "远端同步仍未成功，可在设备列表重试。"
        }
    }

    private var tokenCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 12) {
                Label("Personal Agent 凭证", systemImage: "key.horizontal").font(.headline).accessibilityAddTraits(.isHeader)
                if model.canManageFamily {
                    TextField("凭证名称", text: $tokenLabel)
                    Toggle("允许 L3 窄窗口样本读取", isOn: $allowL3)
                    Toggle("允许写入简报与监控记录", isOn: $writeRecords)
                    Button("签发成员凭证") { issueToken() }.disabled(!canEdit || !validName(trimmed(tokenLabel)) || issuedToken != nil)
                }
                if let token = issuedToken {
                    Card(secondary: true) {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("凭证只在此处显示一次。请保存到受保护的凭据存储。").font(.caption)
                            Text(verbatim: token.token).font(.system(.callout, design: .monospaced))
                            ViewThatFits(in: .horizontal) {
                                HStack { tokenButtons(token) }
                                VStack(alignment: .leading) { tokenButtons(token) }
                            }
                        }
                    }
                }
                ForEach(details.agentTokens) { token in
                    Divider()
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: token.label).fontWeight(.medium)
                            Text(token.scopes.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                            Text("最近使用 \(token.lastUsedAt.map { DesktopDisplay.localTime($0) } ?? "尚未使用")")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("撤销凭证", role: .destructive) {
                            perform { client in
                                try await client.submit(.revokeAgentToken(tokenId: token.id))
                                if isCurrent {
                                    if issuedToken?.tokenId == token.id { issuedToken = nil }
                                    message = "Agent 凭证已撤销。"
                                }
                                model.requestRefresh()
                            }
                        }.disabled(!canEdit)
                    }
                }
            }
        }
    }

    @ViewBuilder private func tokenButtons(_ token: FamilyAgentTokenIssue) -> some View {
        Button("复制 Token") { copySensitive(token.token) }
        Button("复制 MCP 配置") { copySensitive(JSONValue.object(token.mcpConfig).formattedJSON()) }
        if let environment = token.cliEnvironment {
            Button("复制 CLI 环境变量") { copySensitive(environment) }
        }
        Button("关闭凭证") { issuedToken = nil }
    }

    private func issueToken() {
        let label = trimmed(tokenLabel), l3 = allowL3, write = writeRecords
        perform { client in
            let token = try await client.send(FamilyAgentTokenIssue.self, .issueAgentToken(
                memberId: member.id, label: label, allowL3Samples: l3, canWriteRecords: write))
            if isCurrent {
                issuedToken = token
                tokenLabel = ""
                allowL3 = false
                writeRecords = false
            }
            model.requestRefresh()
        }
    }

    private var webhookCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 12) {
                Label("本地防抖 Webhook", systemImage: "bell").font(.headline).accessibilityAddTraits(.isHeader)
                if model.canManageFamily {
                    HStack {
                        TextField("Webhook 名称", text: $webhookLabel)
                        TextField("目标 URL", text: $webhookURL)
                            .textContentType(.URL)
                    }
                    HStack {
                        ForEach(FamilyWebhookEvent.allCases) { event in
                            Toggle(event.label, isOn: Binding(get: { webhookEvents.contains(event) }, set: { enabled in
                                if enabled { webhookEvents.insert(event) } else { webhookEvents.remove(event) }
                            }))
                        }
                    }
                    HStack {
                        Stepper("防抖 \(webhookDelay) 秒", value: $webhookDelay, in: 1...3600)
                        TextField("防抖秒数", value: $webhookDelay, format: .number.grouping(.never))
                            .frame(width: 72).accessibilityLabel("防抖秒数")
                        Spacer()
                    }
                    HStack {
                        Toggle("启用投递", isOn: $webhookEnabled)
                        Toggle("HMAC 签名", isOn: $webhookSign)
                    }
                    Button("添加 Webhook") { saveWebhook() }
                        .disabled(!canEdit || !validName(trimmed(webhookLabel)) || trimmed(webhookURL).isEmpty
                                  || !(1...3600).contains(webhookDelay) || webhookEvents.isEmpty || webhookSecret != nil)
                }
                if let secret = webhookSecret {
                    Card(secondary: true) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("HMAC 签名密钥只显示一次。")
                            Text(verbatim: secret).font(.system(.callout, design: .monospaced))
                            HStack {
                                Button("复制签名密钥") { copySensitive(secret) }
                                Button("关闭密钥") { webhookSecret = nil }
                            }
                        }
                    }
                }
                ForEach(details.webhooks) { hook in webhookRow(hook) }
            }
        }
    }

    private func webhookRow(_ hook: FamilyWebhook) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: hook.label).fontWeight(.medium)
                    Text(verbatim: hook.targetUrl).lineLimit(2)
                    let events = hook.eventTypes.map { FamilyWebhookEvent(rawValue: $0)?.label ?? $0 }.joined(separator: "、")
                    Text("\(events) · 防抖 \(hook.debounceSec) 秒\(hook.signed ? " · HMAC 签名" : "")")
                    if let lastTriggered = hook.lastTriggeredAt {
                        Text("最近投递 \(DesktopDisplay.localTime(lastTriggered)) · \(hook.lastStatusCode.map { "HTTP \($0)" } ?? "网络错误")")
                    }
                }.font(.caption)
                Spacer()
                StatusBadge(text: hook.enabled ? "已启用" : "已停用", tone: hook.enabled ? .healthy : .neutral)
                Button(hook.enabled ? "停用" : "启用") { saveWebhook(hook: hook) }.disabled(!canEdit)
                Button("删除", role: .destructive) {
                    perform { client in
                        try await client.submit(.deleteWebhook(webhookId: hook.id))
                        if isCurrent { message = "Webhook 已删除。" }
                        model.requestRefresh()
                    }
                }.disabled(!canEdit)
            }
        }
    }

    private func saveWebhook(hook: FamilyWebhook? = nil) {
        let action = DesktopAdminAction.saveWebhook(
            memberId: member.id, webhookId: hook?.id, label: hook?.label ?? trimmed(webhookLabel),
            targetURL: hook?.targetUrl ?? trimmed(webhookURL),
            events: hook?.eventTypes.compactMap(FamilyWebhookEvent.init(rawValue:))
                ?? FamilyWebhookEvent.allCases.filter(webhookEvents.contains),
            debounceSeconds: hook?.debounceSec ?? webhookDelay, enabled: hook.map { !$0.enabled } ?? webhookEnabled,
            sign: hook?.signed ?? webhookSign
        )
        perform { client in
            let result = try await client.send(FamilyWebhookSave.self, action)
            if isCurrent {
                if let secret = result.secretHmacB64 { webhookSecret = secret }
                if hook == nil {
                    webhookLabel = ""
                    webhookURL = ""
                    webhookSign = false
                    webhookEnabled = false
                }
                message = "Webhook 已保存。"
            }
            model.requestRefresh()
        }
    }

    private func perform(_ operation: @escaping @MainActor (DesktopAdminClient) async throws -> Void) {
        guard isCurrent, model.beginFamilyChange() else { return }
        busy = true
        message = nil
        managementError = nil
        Task {
            defer { busy = false; model.endFamilyChange() }
            do {
                try await operation(model.managementClient())
            } catch {
                if isCurrent { managementError = error as? DesktopAdminError ?? .invalidResponse }
            }
        }
    }
}

private func trimmed(_ value: String) -> String { value.trimmingCharacters(in: .whitespacesAndNewlines) }
private func validName(_ value: String) -> Bool { (1...80).contains(value.unicodeScalars.count) }

private func copySensitive(_ value: String) {
    let item = NSPasteboardItem()
    item.setString(value, forType: .string)
    item.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
    item.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
    NSPasteboard.general.clearContents()
    NSPasteboard.general.writeObjects([item])
}
