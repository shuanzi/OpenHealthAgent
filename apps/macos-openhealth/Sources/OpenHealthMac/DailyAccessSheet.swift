import AppKit
import SwiftUI
import OpenHealthMacCore

struct DailyAccessSheet: View {
    let model: WorkspaceModel
    let member: FamilyMember
    let device: FamilyDevice
    @Environment(\.dismiss) private var dismiss
    @State private var scope = DailyAccessScope()
    @State private var status: DailyAccessStatus?
    @State private var offer: DailyOfferResponse?
    @State private var image: CGImage?
    @State private var responseText = ""
    @State private var confirmation = ""
    @State private var busy = false
    @State private var error: String?
    @State private var message: String?
    @State private var scanner = false

    private let groupNames = DailyAccessScope.groupNames
    private var bound: [String: JSONValue] {
        ["device_id": .string(device.id), "pairing_epoch": .string(device.pairingEpoch)]
    }
    private var permitsBriefs: Bool { scope.permitsBriefs }
    private var active: Bool { status?.status == "active" }
    private var disabled: Bool { status == nil || status?.status == "disabled" || status?.status == "revoked" }
    private var confirmedResponse: (response: [String: JSONValue], code: String)? {
        try? offer?.confirmation(from: responseText)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 5) {
                    Text("允许手机查看每日健康").font(.title2.weight(.semibold))
                    Text("\(member.displayName) · \(device.displayName)").foregroundStyle(.secondary)
                }
                Spacer()
                Button("完成") { dismiss() }.disabled(busy)
            }
            Text("手机可查看这位成员的 Mac 分析。离线结果从签发起最多保留 48 小时。")
                .font(.callout).foregroundStyle(.secondary)
            if let status {
                Label(status.label, systemImage: active ? "checkmark.shield" : "iphone")
            }
            if let publication = status?.publication {
                Text(publication.label).font(.caption).foregroundStyle(.secondary)
            }
            if let error { Text(error).foregroundStyle(.red).accessibilityIdentifier("daily-access-error") }
            if let message { Text(message).foregroundStyle(.secondary) }
            if busy { ProgressView().controlSize(.small) }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if disabled || active {
                        scopeControls
                        if disabled {
                            Button("生成本人设备授权码") { createOffer() }
                                .buttonStyle(.borderedProminent).disabled(busy || scope.groups.isEmpty)
                        } else if let granted = status?.scope {
                            Button("收窄授权范围") { restrict() }
                                .disabled(busy || scope == granted || !scope.isSubset(of: granted))
                            Text("扩大范围需要先撤销，再用手机确认新的授权码。")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    if let offer {
                        if let image {
                            Image(decorative: image, scale: 1).interpolation(.none).resizable()
                                .scaledToFit().frame(width: 252, height: 252).padding(10).background(.white)
                                .accessibilityLabel("使用已配对的手机扫描每日健康授权码")
                        }
                        Text("用这台手机扫描，确认接收范围后，将手机回码导入此处。授权码 10 分钟有效。")
                        Button("复制授权 JSON") {
                            do { copy(try offer.json) }
                            catch { self.error = "无法生成授权码，请重新生成。" }
                        }
                        HStack {
                            Button("扫描手机回码") { scanner = true }.disabled(busy)
                            Button("粘贴手机回码") { responseText = NSPasteboard.general.string(forType: .string) ?? "" }
                                .disabled(busy)
                        }
                        TextEditor(text: $responseText).font(.system(.caption, design: .monospaced))
                            .frame(minHeight: 70, maxHeight: 110).disabled(busy)
                            .accessibilityLabel("手机每日健康回码")
                        if let parsed = confirmedResponse {
                            Text("核对手机上的短码 \(FamilyPairingSession.displayConfirmationCode(parsed.code))")
                                .font(.headline).textSelection(.enabled)
                            TextField("输入手机显示的六位短码", text: $confirmation)
                                .textFieldStyle(.roundedBorder).disabled(busy)
                            Button("确认开通") { confirm(parsed.response, code: parsed.code) }
                                .buttonStyle(.borderedProminent)
                                .disabled(busy || FamilyPairingSession.normalizedConfirmationCode(confirmation) != parsed.code)
                        } else if !responseText.isEmpty {
                            Text("回码与当前授权不符，请重新扫描或粘贴完整内容。")
                                .foregroundStyle(.red).font(.caption)
                        }
                    }
                    if let grant = status?.grantId ?? offer?.grantId, status?.status != "revoked" {
                        Divider()
                        Button("撤销手机分析访问", role: .destructive) { revoke(grant) }.disabled(busy)
                        Text("撤销确认后停止下载。完全离线的手机在原签名截止时失效。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Spacer()
                Button("刷新授权状态") { load() }.disabled(busy)
            }
        }.padding(24).frame(width: 560, height: 720)
            .task { load() }
            .onChange(of: scope.groups) { _, _ in if !permitsBriefs { scope.briefs = false } }
            .onChange(of: scope.hideScores) { _, _ in if !permitsBriefs { scope.briefs = false } }
            .onDisappear { responseText = ""; confirmation = ""; offer = nil; image = nil }
            .sheet(isPresented: $scanner) {
                MacQRScannerSheet { responseText = $0; confirmation = "" }
            }
    }

    private var scopeControls: some View {
        GroupBox("允许展示的分析") {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(groupNames, id: \.0) { key, label in
                    Toggle(label, isOn: Binding(get: { scope.groups.contains(key) }, set: { selected in
                        scope.groups = (selected ? Array(Set(scope.groups + [key])) : scope.groups.filter { $0 != key }).sorted()
                    })).disabled(busy || (active && status?.scope?.groups.contains(key) != true))
                }
                Stepper("可回看 \(scope.days) 天", value: $scope.days, in: 1...(status?.dayLimit ?? 60))
                Toggle("包含已归档的晨间与晚间简报", isOn: $scope.briefs)
                    .disabled(busy || !permitsBriefs || (active && status?.scope?.briefs != true))
                Text("简报需开启全部五组，包括生活记录，并关闭隐藏评分。否则整条简报收起。")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("强制隐藏评分与评分依据", isOn: $scope.hideScores)
                    .disabled(busy || (active && status?.scope?.hideScores == true))
                Text("准备度和综合趋势需要相应的睡眠、心率、活动等依据。关组后可能收起整块分析。")
                    .font(.caption).foregroundStyle(.secondary)
            }.padding(6)
        }.disabled(busy)
    }

    private func perform(_ operation: @escaping @MainActor (DesktopAdminClient) async throws -> Void) {
        guard model.beginFamilyChange() else { return }
        busy = true
        error = nil
        message = nil
        Task { @MainActor in
            defer { busy = false; model.endFamilyChange() }
            do { try await operation(model.managementClient()) }
            catch { self.error = (error as? DesktopAdminError)?.localizedDescription ?? "操作暂时无法完成，请刷新后重试。" }
        }
    }

    private func load() {
        perform { client in
            let value = try await client.send(DailyAccessStatus.self, .daily(operation: .status, body: bound))
            status = value
            scope = value.editableScope
            if let data = value.offer {
                offer = DailyOfferResponse(offer: data)
                image = try offer?.qrImage()
            } else { offer = nil; image = nil }
        }
    }

    private func createOffer() {
        perform { client in
            let value = try await client.send(DailyOfferResponse.self,
                .daily(operation: .offers, body: bound.merging(["scope": scope.value]) { _, new in new }))
            guard value.memberId == member.id, value.deviceId == device.id else { throw DesktopAdminError.invalidResponse }
            offer = value
            image = try value.qrImage()
            status = try await client.send(DailyAccessStatus.self, .daily(operation: .status, body: bound))
            message = "请在手机上确认接收范围。"
        }
    }

    private func confirm(_ response: [String: JSONValue], code: String) {
        guard let grant = offer?.grantId else { return }
        perform { client in
            let value = try await client.send(DailyAccessChange.self, .daily(operation: .confirm,
                body: ["grant_id": .string(grant), "response": .object(response), "confirmation_code": .string(code)]))
            guard value.grantId == grant else { throw DesktopAdminError.invalidResponse }
            offer = nil; image = nil; responseText = ""; confirmation = ""
            status = try await client.send(DailyAccessStatus.self, .daily(operation: .status, body: bound))
            message = "已提交开通，等待远端确认。"
        }
    }

    private func restrict() {
        guard let grant = status?.grantId else { return }
        perform { client in
            _ = try await client.send(DailyAccessChange.self, .daily(operation: .restrict,
                body: ["grant_id": .string(grant), "scope": scope.value]))
            status = try await client.send(DailyAccessStatus.self, .daily(operation: .status, body: bound))
            message = "已停止旧范围发布，远端调整待确认。"
        }
    }

    private func revoke(_ grant: String) {
        perform { client in
            _ = try await client.send(DailyAccessChange.self,
                .daily(operation: .revoke, body: ["grant_id": .string(grant)]))
            offer = nil; image = nil; responseText = ""
            status = try await client.send(DailyAccessStatus.self, .daily(operation: .status, body: bound))
            message = "已停止发布，远端撤销待确认。"
        }
    }

    private func copy(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }
}
