import AppKit
import SwiftUI
import OpenHealthMacCore

struct FamilyControlView: View {
    let model: WorkspaceModel
    let scroll: ScrollViewProxy
    @State private var memberForm: MemberForm?
    @State private var operationInProgress = false
    @State private var message: String?
    @State private var managementError: DesktopAdminError?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            PageHeader(title: "家庭与管控", subtitle: "管理家庭成员、同步设备与 Personal Agent 授权")
            if !model.supportsFamily {
                Card {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("当前本机服务尚未提供家庭管理。")
                        Button("一键升级为家庭健康仓库…") { model.presentSetupWizard(mode: .upgrade) }
                            .buttonStyle(.borderedProminent)
                    }
                }
            } else {
                if !model.canManageFamily {
                    Card(secondary: true) {
                        VStack(alignment: .leading, spacing: 6) {
                            Label(model.adminConfigurationError?.localizedDescription ?? "尚未配置本机管理凭据。",
                                  systemImage: "lock.shield")
                            Text("可继续浏览成员状态。签发本机管理凭据后点击刷新。").font(.caption)
                            if model.adminConfigurationError == .configurationMissing {
                                Button("打开初始化与升级向导…") { model.presentSetupWizard() }
                                    .buttonStyle(.borderedProminent)
                            }
                            DisclosureGroup("查看本机管理授权指引") {
                                if let url = URL(string: "https://github.com/shuanzi/OpenHealthAgent/blob/main/docs/deployment/family_warehouse_and_agent_runbook.md#2-签发轮换与吊销桌面凭据desktop-readjson-与-desktop-adminjson") {
                                    Link("打开家庭仓库管理凭据说明", destination: url)
                                }
                            }
                        }
                    }
                }
                if let managementError {
                    Label(managementError.localizedDescription, systemImage: "exclamationmark.circle").font(.callout)
                } else if let message {
                    Label(message, systemImage: "info.circle").font(.callout)
                }
                RelaySetupCopyButton(bootstrap: model.bootstrapController())
                membersCard
                if let member = model.selectedMember {
                    MemberResourceControls(model: model, member: member).id(member.id)
                        .task(id: model.familyControlDestination) {
                            guard let destination = model.familyControlDestination else { return }
                            await Task.yield()
                            guard !Task.isCancelled, model.section == .familyControl else { return }
                            scroll.scrollTo(destination, anchor: .top)
                            model.familyControlDestination = nil
                        }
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
    @State private var devicePage = 1
    @State private var tokenPage = 1
    @State private var webhookPage = 1
    @State private var visible = false
    @State private var message: String?
    @State private var managementError: DesktopAdminError?
    @State private var deviceName = ""
    @State private var includeDailyAnalysis = true
    @State private var pairingDailyScope = DailyAccessScope()
    @State private var pairing: FamilyPairingSession?
    @State private var repairDevice: FamilyDevice?
    @State private var dailyDevice: FamilyDevice?
    @State private var deviceToRevoke: FamilyDevice?
    @State private var qrImage: CGImage?
    @State private var responseText = ""
    @State private var confirmationCode = ""
    @State private var fallbackExpanded = false
    @State private var scannerPresented = false
    @State private var mailboxMessage: String?
    @FocusState private var codeFocused: Bool
    @AccessibilityFocusState private var onlineCodeFocused: Bool
    @State private var tokenLabel = ""
    @State private var allowL3 = false
    @State private var writeRecords = false
    @State private var readMemory = false
    @State private var writeMemory = false
    @State private var issuedToken: FamilyAgentTokenIssue?
    @State private var webhookLabel = ""
    @State private var webhookURL = ""
    @State private var webhookDelay = 60
    @State private var webhookEvents: Set<FamilyWebhookEvent> = [.dailySyncUpdated]
    @State private var webhookEnabled = false
    @State private var webhookSign = false
    @State private var webhookSecret: FamilyWebhookSave?
    @State private var webhookEventDrafts: [String: Set<FamilyWebhookEvent>] = [:]
    @State private var rotatingWebhook: FamilyWebhook?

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
            if let preferences = model.memberPreferences {
                MemberPreferencesCard(model: model, preferences: preferences)
            }
            pairingCard.id(FamilyControlDestination.pairing)
                .alert("撤销这部手机的配对？", isPresented: Binding(
                    get: { deviceToRevoke != nil },
                    set: { if !$0 { deviceToRevoke = nil } }
                ), presenting: deviceToRevoke) { device in
                    Button("取消", role: .cancel) {}
                    Button("撤销配对", role: .destructive) { revokeDevice(device) }
                } message: { device in
                    Text("「\(device.displayName)」将停止同步，已有的每日健康授权也会撤销。若要查看每日分析，请取消并点设备旁的「每日健康」。")
                }
            tokenCard.id(FamilyControlDestination.agent)
            webhookCard.id(FamilyControlDestination.webhooks)
        }
        .onAppear { visible = true; prefillDeviceName() }
        .onDisappear {
            visible = false
            clearInvite()
            deviceToRevoke = nil
            issuedToken = nil
            webhookSecret = nil
            rotatingWebhook = nil
            webhookEventDrafts = [:]
        }
        .sheet(item: $webhookSecret) { WebhookSecretSheet(result: $0) }
        .alert("轮换签名密钥？", isPresented: Binding(get: { rotatingWebhook != nil }, set: { if !$0 { rotatingWebhook = nil } })) {
            Button("取消", role: .cancel) { rotatingWebhook = nil }
            Button("轮换密钥", role: .destructive) {
                if let hook = rotatingWebhook { saveWebhook(hook: hook, rotateSecret: true) }
                rotatingWebhook = nil
            }
        } message: {
            Text("旧密钥及旧待发任务将失效。请立即将一次性展示的新 Standard Webhooks 密钥同步更新到 Hermes 配置。")
        }
        .task(id: pairing?.invitation.mailboxId) {
            if let mailboxId = pairing?.invitation.mailboxId { await pollMailbox(mailboxId) }
        }
        .onChange(of: pairing?.onlineResponse?.confirmationCode) { _, code in
            if code != nil { onlineCodeFocused = true }
        }
        .sheet(item: $dailyDevice) { device in
            DailyAccessSheet(model: model, member: member, device: device)
        }
        .sheet(isPresented: $scannerPresented, onDismiss: {
            if !responseText.isEmpty { codeFocused = true }
        }) {
            MacQRScannerSheet {
                guard visible, scannerPresented else { return }
                responseText = $0
                confirmationCode = ""
            }
        }
    }

    private var pairingCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 12) {
                Label("连接 iPhone", systemImage: "qrcode.viewfinder").font(.headline).accessibilityAddTraits(.isHeader)
                Text("为 \(member.displayName) 绑定 HealthBridge 设备。下方选项也适用于同设备重新配对。已配对的手机可直接点「每日健康」开通分析。")
                    .font(.callout).foregroundStyle(.secondary)
                if model.canManageFamily {
                    if let pairing {
                        invitationControls(pairing, image: qrImage)
                    } else {
                        pairingOptions
                        HStack {
                            TextField("设备名称", text: $deviceName)
                                .onSubmit {
                                    if canEdit && validName(effectiveDeviceName) && (!includeDailyAnalysis || pairingDailyScope.isValid) {
                                        createInvite()
                                    }
                                }
                            Button("生成连接二维码") { createInvite() }
                                .disabled(!canEdit || !validName(effectiveDeviceName) || (includeDailyAnalysis && !pairingDailyScope.isValid))
                        }
                    }
                }
                LocalPageControls(page: LocalPage(details.devices, page: devicePage, size: 10), move: { devicePage = $0 })
                ForEach(LocalPage(details.devices, page: devicePage, size: 10).items) { device in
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
                        if status == .active {
                            Button("每日健康") { dailyDevice = device }.disabled(!canEdit)
                        }
                        if let label = device.retryLabel {
                            Button(label) { retryDevice(device) }.disabled(!canEdit)
                        }
                        if device.canRevoke {
                            Button("撤销配对", role: .destructive) { deviceToRevoke = device }.disabled(!canEdit)
                        } else if status == .revoked {
                            Button("重新配对") { createInvite(for: device) }
                                .disabled(!canEdit || !device.canRePair(with: pairing?.invitation.invite)
                                          || (includeDailyAnalysis && !pairingDailyScope.isValid))
                        }
                    }
                }
            }
        }
    }

    private var pairingOptions: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("同步并允许这部 iPhone 查看本人分析", isOn: $includeDailyAnalysis)
                .accessibilityIdentifier("pairing-include-daily")
            Text(includeDailyAnalysis
                 ? "默认提供近 60 天的活动、身体、心率与睡眠分析。手机可收窄范围或选择仅同步；双方核对一次六位数字后确认。"
                 : "仅同步健康数据。使用兼容旧版的配对码，日后可在设备旁独立开通每日健康。")
                .font(.caption).foregroundStyle(.secondary)
            if includeDailyAnalysis {
                DisclosureGroup("提供的本人分析范围") {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(DailyAccessScope.groupNames, id: \.0) { key, label in
                            Toggle(label, isOn: Binding(get: { pairingDailyScope.groups.contains(key) }, set: { selected in
                                pairingDailyScope.groups = (selected ? Array(Set(pairingDailyScope.groups + [key]))
                                    : pairingDailyScope.groups.filter { $0 != key }).sorted()
                                if !pairingDailyScope.permitsBriefs { pairingDailyScope.briefs = false }
                            }))
                        }
                        Stepper("可回看 \(pairingDailyScope.days) 天", value: $pairingDailyScope.days, in: 1...60)
                        Toggle("强制隐藏评分与评分依据", isOn: $pairingDailyScope.hideScores)
                            .onChange(of: pairingDailyScope.hideScores) { _, _ in
                                if !pairingDailyScope.permitsBriefs { pairingDailyScope.briefs = false }
                            }
                        Toggle("允许包含已归档的晨间与晚间简报", isOn: $pairingDailyScope.briefs)
                            .disabled(!pairingDailyScope.permitsBriefs)
                        Text("简报默认关闭。须两端明确同意、全部五组可见且不隐藏评分，才会展示。")
                            .font(.caption).foregroundStyle(.secondary)
                    }.padding(.top, 6)
                }
                Text(pairingDailyScope.summary).font(.caption).foregroundStyle(.secondary)
            }
        }.disabled(!canEdit)
    }

    private var effectiveDeviceName: String {
        let name = trimmed(deviceName)
        if !name.isEmpty { return name }
        let suffix = "的 iPhone"
        return String(String.UnicodeScalarView(member.displayName.unicodeScalars.prefix(80 - suffix.unicodeScalars.count))) + suffix
    }

    private func prefillDeviceName() {
        if trimmed(deviceName).isEmpty { deviceName = effectiveDeviceName }
    }

    private func invitationControls(_ session: FamilyPairingSession, image: CGImage?) -> some View {
        let invite = session.invitation.invite
        return TimelineView(.periodic(from: .now, by: 1)) { context in
            let expires = max(0, Int(ceil(invite.expiresAt.timeIntervalSince(context.date))))
            VStack(alignment: .leading, spacing: 12) {
                if let scope = invite.dailyOffer?.scope {
                    Text("本次提供：同步及本人分析 · \(scope.summary)").font(.callout)
                    Text("手机确认的实际范围会在下方显示；分析开通失败会独立重试，不影响数据同步。")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("本次仅同步健康数据。").font(.callout)
                }
                if session.enrollmentResult != nil {
                    if session.invitation.mailboxId != nil && expires > 0 && !session.isMailboxCompleted {
                        Text(mailboxMessage ?? "等待向手机发送绑定确认…").font(.callout).foregroundStyle(.secondary)
                    }
                    Button("关闭配对进度") { clearInvite() }.disabled(busy)
                } else if expires == 0 {
                    HStack {
                        StatusBadge(text: "邀请已过期", tone: .warning)
                        Button("重新生成邀请") { createInvite(for: repairDevice) }.disabled(!canEdit)
                        Button("关闭邀请") { clearInvite() }.disabled(busy)
                    }
                } else {
                    if session.invitation.mailboxId == nil {
                        VStack(alignment: .leading, spacing: 8) {
                            Label(invite.dailyOffer != nil
                                  ? "本次未能创建在线配对信箱，无法只扫码一次。已保留本人分析范围，请使用下方摄像头回扫或可信本机粘贴导入完整手机回码，再核对一次短码。"
                                  : "本次未能创建在线配对信箱，已生成离线仅同步邀请码。请使用下方摄像头回扫或粘贴手机回码；若云端中转尚未配置连通，请先验证连接后再激活设备。",
                                  systemImage: "exclamationmark.triangle")
                                .fixedSize(horizontal: false, vertical: true)
                            Button("验证云端中转") { Task { await model.verifyRelayConnection() } }
                                .disabled(!model.canManageFamily || model.isVerifyingRelay)
                            RelayVerificationStatusView(model: model)
                        }
                        .padding(12)
                        .background(.yellow.opacity(0.18), in: RoundedRectangle(cornerRadius: 8))
                    }
                    if let response = session.onlineResponse {
                        confirmationCard(response)
                    } else {
                        HStack(alignment: .top, spacing: 14) {
                            if let image {
                                Image(decorative: image, scale: 1).interpolation(.none).resizable()
                                    .scaledToFit().frame(width: 260, height: 260).accessibilityLabel("手机扫码配对邀请")
                            }
                            VStack(alignment: .leading, spacing: 8) {
                                Text("家庭配对码").font(.headline)
                                Text("请用 HealthBridge「家庭配对」扫码。配对码含凭据，请勿截图或转发。")
                                    .font(.callout).fixedSize(horizontal: false, vertical: true)
                                Text(session.invitation.mailboxId == nil
                                     ? "请用手机扫描邀请，随后用 Mac 扫描手机回码。"
                                     : "手机扫一次此二维码即可，等待手机自动回传…")
                                    .font(.callout).fixedSize(horizontal: false, vertical: true)
                                Text("邀请剩余 \(expires / 60):\(String(format: "%02d", expires % 60))")
                                    .font(.caption).monospacedDigit()
                                Button("复制邀请 JSON") { copySensitive(session.invitation.qrPayload) }.disabled(!canEdit)
                                Button("关闭邀请") { clearInvite() }.disabled(busy)
                            }
                        }
                    }
                    if let mailboxMessage { Text(mailboxMessage).font(.caption).foregroundStyle(.secondary) }
                    offlineControls(invite)
                }
            }
        }
    }

    private func confirmationCard(_ response: FamilyDeviceResponse) -> some View {
        Card(secondary: true) {
            VStack(alignment: .leading, spacing: 10) {
                Label("已收到手机回码", systemImage: "iphone.and.arrow.forward").font(.headline)
                let code = response.confirmationCode
                Text(FamilyPairingSession.displayConfirmationCode(code))
                    .font(.system(size: 44, weight: .semibold, design: .monospaced))
                    .accessibilityLabel(code.map { String($0) }.joined(separator: " "))
                    .accessibilityFocused($onlineCodeFocused)
                Text("请核对手机屏幕是否显示相同 6 位数字").font(.callout)
                Text(response.consentSummary).font(.callout).accessibilityIdentifier("pairing-accepted-scope")
                HStack {
                    Button("数字一致，确认绑定") {
                        guard let pairing else { return }
                        do { confirmInvite(try pairing.enrollmentAction()) }
                        catch { managementError = .invalidDeviceResponse }
                    }.buttonStyle(.borderedProminent).disabled(!canEdit)
                    Button("数字不符 / 放弃") { clearInvite() }.disabled(busy)
                }
            }
        }
    }

    private func offlineControls(_ invite: FamilyPairingInvitation) -> some View {
        DisclosureGroup("网络受限未自动收到？使用摄像头回扫或粘贴回码", isExpanded: $fallbackExpanded) {
            let response = try? invite.deviceResponse(from: responseText)
            let normalizedCode = FamilyPairingSession.normalizedConfirmationCode(confirmationCode)
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Button("用 Mac 摄像头扫手机回码") { scannerPresented = true }
                    Button("粘贴手机回码") {
                        if let value = NSPasteboard.general.string(forType: .string) {
                            responseText = value
                            confirmationCode = ""
                            codeFocused = true
                        }
                    }
                }.disabled(!canEdit)
                TextEditor(text: $responseText).font(.system(.caption, design: .monospaced))
                    .frame(height: 80).border(.secondary.opacity(0.35))
                    .accessibilityLabel("手机回码 JSON").disabled(busy)
                if let response {
                    Text("Mac 短码 \(FamilyPairingSession.displayConfirmationCode(response.confirmationCode))")
                        .font(.headline).monospacedDigit()
                    Text(response.consentSummary).font(.callout)
                } else if !responseText.isEmpty {
                    Text("回码无效或与当前邀请不符。").font(.caption).foregroundStyle(.secondary)
                }
                TextField("输入手机上显示的 6 位短码", text: $confirmationCode)
                    .focused($codeFocused).disabled(busy)
                Button("核对短码并提交") {
                    guard let response, Date() < invite.expiresAt else { return }
                    confirmInvite(.enroll(memberId: member.id, deviceResponse: response, confirmationCode: normalizedCode))
                }.disabled(!canEdit || response?.confirmationCode != normalizedCode)
            }.padding(.top, 8)
        }
    }

    private func createInvite(for device: FamilyDevice? = nil) {
        prefillDeviceName()
        let name = device?.displayName ?? effectiveDeviceName
        let dailyScope = includeDailyAnalysis ? pairingDailyScope : nil
        perform { client in
            let result = try await client.createPairingInvitation(memberId: member.id, deviceDisplayName: name,
                                                                  deviceId: device?.id, dailyScope: dailyScope)
            guard isCurrent else { return }
            let image = try result.qrImage()
            clearInvite()
            pairing = FamilyPairingSession(invitation: result)
            repairDevice = device
            qrImage = image
            fallbackExpanded = result.mailboxId == nil
        }
    }

    private func pollMailbox(_ mailboxId: String) async {
        while !Task.isCancelled, let session = pairing, session.invitation.mailboxId == mailboxId,
              Date() < session.invitation.invite.expiresAt {
            do { try await Task.sleep(for: .milliseconds(1500)) }
            catch { return }
            guard !Task.isCancelled, isCurrent, let current = pairing, current.invitation.mailboxId == mailboxId,
                  Date() < current.invitation.invite.expiresAt else { return }
            if busy || current.onlineResponse != nil { continue }
            do {
                let result = try await model.managementClient().pollPairingMailbox(mailboxId: mailboxId)
                guard !Task.isCancelled, isCurrent, !busy, var latest = pairing,
                      latest.invitation.mailboxId == mailboxId, Date() < latest.invitation.invite.expiresAt else { continue }
                try latest.receive(result)
                mailboxMessage = nil
                pairing = latest
                if latest.isMailboxCompleted {
                    message = "绑定确认已发送，手机可以开始同步。" + (latest.consentSummary.map { " " + $0 } ?? "")
                    clearInvite()
                    model.requestRefresh()
                    return
                }
            } catch {
                guard !Task.isCancelled, isCurrent, pairing?.invitation.mailboxId == mailboxId else { return }
                let failure = error as? DesktopAdminError
                switch failure {
                case .runtimeOffline, .serviceUnavailable:
                    mailboxMessage = "暂时无法连接配对信箱，正在重试。也可以使用回码继续。"
                default:
                    mailboxMessage = "当前配对信箱已不可用，可以使用手机回码继续。"
                    fallbackExpanded = true
                    return
                }
            }
        }
    }

    private func confirmInvite(_ action: DesktopAdminAction) {
        perform { client in
            defer { model.requestRefresh() }
            let result = try await client.send(FamilyPairingResult.self, action)
            guard isCurrent, var session = pairing else { return }
            try session.recordEnrollment(result)
            showPairingResult(result)
            if case .enroll(_, let response, _, _) = action, result.status == .active || result.status == .pending {
                message = (message ?? "") + " " + response.consentSummary
                if response.dailyScope != nil {
                    message = (message ?? "") + " 分析开通由本机服务独立重试，可在设备旁的「每日健康」查看状态。"
                }
            }
            if session.invitation.mailboxId == nil { clearInvite() }
            else {
                pairing = session
                qrImage = nil
                responseText = ""
                confirmationCode = ""
            }
        }
    }

    private func clearInvite() {
        pairing = nil
        repairDevice = nil
        qrImage = nil
        responseText = ""
        confirmationCode = ""
        mailboxMessage = nil
        fallbackExpanded = false
        scannerPresented = false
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
                    if model.memberPreferences != nil {
                        Toggle("允许读取本机 Markdown 记忆 (memory:read)", isOn: $readMemory)
                        Toggle("允许写入本机 Markdown 记忆 (memory:write)", isOn: $writeMemory)
                    }
                    Button("签发成员凭证") { issueToken() }.disabled(!canEdit || !validName(trimmed(tokenLabel)) || issuedToken != nil)
                }
                if let token = issuedToken {
                    Card(secondary: true) {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("凭证只在此处显示一次。请保存到受保护的凭据存储。").font(.caption)
                            Text(verbatim: token.token).font(.system(.callout, design: .monospaced))
                            AgentCredentialActions(token: token) { issuedToken = nil }
                        }
                    }
                }
                LocalPageControls(page: LocalPage(details.agentTokens, page: tokenPage, size: 10), move: { tokenPage = $0 })
                ForEach(LocalPage(details.agentTokens, page: tokenPage, size: 10).items) { token in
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

    private func issueToken() {
        let label = trimmed(tokenLabel), l3 = allowL3, write = writeRecords
        let memoryRead = model.memberPreferences == nil ? nil : readMemory
        let memoryWrite = model.memberPreferences != nil && writeMemory
        perform { client in
            let token = try await client.send(FamilyAgentTokenIssue.self, .issueAgentToken(
                memberId: member.id, label: label, allowL3Samples: l3, canWriteRecords: write, canWriteMemory: memoryWrite, canReadMemory: memoryRead))
            if isCurrent {
                issuedToken = token
                tokenLabel = ""
                allowL3 = false
                writeRecords = false
                readMemory = false
                writeMemory = false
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
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), alignment: .leading)], alignment: .leading) {
                        ForEach(FamilyWebhookEvent.allCases) { event in
                            Toggle(event.label, isOn: Binding(get: { webhookEvents.contains(event) }, set: { enabled in
                                if enabled { webhookEvents.insert(event) } else { webhookEvents.remove(event) }
                            }))
                        }
                    }
                    Button("全选定时协作事件") { webhookEvents.formUnion(FamilyWebhookEvent.scheduledEvents) }
                        .disabled(!canEdit)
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
                LocalPageControls(page: LocalPage(details.webhooks, page: webhookPage, size: 10), move: { webhookPage = $0 })
                ForEach(LocalPage(details.webhooks, page: webhookPage, size: 10).items) { hook in webhookRow(hook) }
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
                if hook.signed {
                    Button("轮换密钥…") { rotatingWebhook = hook }.disabled(!canEdit || webhookSecret != nil)
                }
                Button("删除", role: .destructive) {
                    perform { client in
                        try await client.submit(.deleteWebhook(webhookId: hook.id))
                        if isCurrent { message = "Webhook 已删除。" }
                        model.requestRefresh()
                    }
                }.disabled(!canEdit)
            }
            if model.canManageFamily {
                DisclosureGroup("编辑订阅事件") {
                    VStack(alignment: .leading, spacing: 8) {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), alignment: .leading)], alignment: .leading) {
                            ForEach(FamilyWebhookEvent.allCases) { event in
                                Toggle(event.label, isOn: Binding(get: { events(for: hook).contains(event) }, set: { selected in
                                    var draft = events(for: hook)
                                    if selected { draft.insert(event) } else { draft.remove(event) }
                                    webhookEventDrafts[hook.id] = draft
                                }))
                            }
                        }
                        HStack {
                            Button("全选定时协作事件") {
                                webhookEventDrafts[hook.id] = events(for: hook).union(FamilyWebhookEvent.scheduledEvents)
                            }
                            Button("保存订阅事件") { saveWebhook(hook: hook, eventOverride: events(for: hook)) }
                                .disabled(events(for: hook).isEmpty)
                        }
                        Text("选择不会自动保存；OHA 订阅原子事件，Hermes 订阅还须包含 batch。")
                            .font(.caption).foregroundStyle(.secondary)
                    }.padding(.top, 8)
                }.disabled(!canEdit)
            }
        }
    }

    private func events(for hook: FamilyWebhook) -> Set<FamilyWebhookEvent> {
        webhookEventDrafts[hook.id] ?? Set(hook.eventTypes.compactMap(FamilyWebhookEvent.init(rawValue:)))
    }

    private func saveWebhook(hook: FamilyWebhook? = nil, rotateSecret: Bool = false, eventOverride: Set<FamilyWebhookEvent>? = nil) {
        let selectedEvents = eventOverride.map { chosen in FamilyWebhookEvent.allCases.filter(chosen.contains) }
            ?? hook?.eventTypes.compactMap(FamilyWebhookEvent.init(rawValue:))
            ?? FamilyWebhookEvent.allCases.filter(webhookEvents.contains)
        let action = DesktopAdminAction.saveWebhook(
            memberId: member.id, webhookId: hook?.id, label: hook?.label ?? trimmed(webhookLabel),
            targetURL: hook?.targetUrl ?? trimmed(webhookURL),
            events: selectedEvents,
            debounceSeconds: hook?.debounceSec ?? webhookDelay,
            enabled: hook.map { rotateSecret || eventOverride != nil ? $0.enabled : !$0.enabled } ?? webhookEnabled,
            sign: hook?.signed ?? webhookSign, rotateSecret: rotateSecret ? true : nil
        )
        perform { client in
            let result = try await client.send(FamilyWebhookSave.self, action)
            if isCurrent {
                if result.secretHmacB64 != nil || result.signingSecret != nil || result.standardWebhookSecret != nil { webhookSecret = result }
                if let hook { webhookEventDrafts[hook.id] = nil }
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

private struct WebhookSecretSheet: View {
    let result: FamilyWebhookSave
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Webhook 一次性签名密钥").font(.title2)
            Text("关闭后不能再次查看。请保存到受保护的凭据存储；轮换后需同步更新 Hermes。")
            if let original = result.secretHmacB64 ?? result.signingSecret {
                secretRow("OHA 原签名密钥（secret_hmac_b64）", value: original)
            }
            if let standard = result.standardWebhookSecret {
                secretRow("Hermes 原生 Standard Webhooks 密钥（whsec_…）", value: standard)
            } else {
                Text("当前后台未返回 Standard Webhooks 密钥。请升级后台后轮换密钥。").font(.caption)
            }
            Divider()
            Text("Hermes 订阅参考命令（占位符）").font(.headline)
            Text(verbatim: FamilyWebhookSave.hermesSubscribeTemplate)
                .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Text("将 STANDARD_WEBHOOK_SECRET 替换为上面的 whsec_… 密钥，并填写已授权的个人平台与目标。Hermes 须订阅 batch；OHA 原子事件中不包含 batch。请先核对本机 hermes webhook subscribe --help。")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("复制 Hermes 订阅命令模板") { copySensitive(FamilyWebhookSave.hermesSubscribeTemplate) }
                Spacer()
                Button("关闭密钥") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }.padding(24).frame(width: 680)
    }

    private func secretRow(_ title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            Text(verbatim: value).font(.system(.callout, design: .monospaced))
            Button("复制\(title)") { copySensitive(value) }
        }
    }
}

private func trimmed(_ value: String) -> String { value.trimmingCharacters(in: .whitespacesAndNewlines) }
private func validName(_ value: String) -> Bool { (1...80).contains(value.unicodeScalars.count) }

func copySensitive(_ value: String) {
    let item = NSPasteboardItem()
    item.setString(value, forType: .string)
    item.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
    item.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
    NSPasteboard.general.clearContents()
    NSPasteboard.general.writeObjects([item])
}
