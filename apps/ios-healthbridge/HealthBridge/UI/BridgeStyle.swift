import SwiftUI

enum BridgeStyle {
    static let background = Color.white
    static let ink = Color.black
    static let secondary = Color(white: 0.357)
    static let surface = Color(white: 0.957)
    static let line = Color(white: 0.863)
    static let controlBorder = Color(white: 0.541)
    static let disabled = Color(white: 0.898)
    static let selected = Color(red: 245 / 255, green: 253 / 255, blue: 80 / 255)
}

struct BridgeButtonStyle: ButtonStyle {
    var secondary = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.semibold))
            .labelStyle(BridgeActionLabelStyle())
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, minHeight: 28)
            .padding(.horizontal, 16)
            .padding(.vertical, 13)
            .foregroundStyle(isEnabled ? (secondary ? .black : .white) : Color(white: 0.4))
            .background(isEnabled ? (secondary ? BridgeStyle.surface : .black) : BridgeStyle.disabled)
            .clipShape(RoundedRectangle(cornerRadius: 17))
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}

private struct BridgeActionLabelStyle: LabelStyle {
    @Environment(\.dynamicTypeSize) private var typeSize

    func makeBody(configuration: Configuration) -> some View {
        if typeSize.isAccessibilitySize {
            configuration.title
        } else {
            HStack { configuration.icon; configuration.title }
        }
    }
}

struct BridgeInfoButton: View {
    let title: String
    let text: String
    let identifier: String
    @State private var presented = false
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Button { presented = true } label: {
            Image(systemName: "info.circle").font(.body)
                .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(BridgeStyle.secondary)
        .accessibilityLabel(title)
        .accessibilityIdentifier(identifier)
        .popover(isPresented: $presented) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top) {
                    Text(title).font(.headline)
                    Spacer(minLength: 8)
                    Button { presented = false } label: {
                        Image(systemName: "xmark").frame(minWidth: 44, minHeight: 44)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("关闭说明")
                    .accessibilityIdentifier("close-info")
                }
                ScrollView {
                    Text(text).font(.subheadline)
                        .accessibilityIdentifier("info-text")
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.scrollBounceBehavior(.basedOnSize)
            }
            .padding(20)
            .frame(idealWidth: 320, maxWidth: 420, idealHeight: typeSize.isAccessibilitySize ? 480 : 280)
            .foregroundStyle(BridgeStyle.ink)
            .presentationBackground(BridgeStyle.background)
            .presentationCompactAdaptation(typeSize.isAccessibilitySize ? .sheet : .popover)
            .presentationDetents([.medium, .large])
        }
    }
}

struct BridgeHeader: View {
    let title: String
    let help: String
    let identifier: String
    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Text(title).font(.largeTitle.weight(.semibold))
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier(identifier)
            BridgeInfoButton(title: title + "说明", text: help, identifier: identifier + "-info")
        }
    }
}

struct BridgeIcon: View {
    let name: String
    var body: some View {
        Image(systemName: name).font(.title3)
            .frame(width: 44, height: 44)
            .background(BridgeStyle.surface, in: RoundedRectangle(cornerRadius: 13))
            .accessibilityHidden(true)
    }
}

struct BridgeError: View {
    let message: String
    let identifier: String
    var body: some View {
        Label(message, systemImage: "exclamationmark.circle")
            .font(.subheadline).fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading).padding(16)
            .background(BridgeStyle.surface, in: RoundedRectangle(cornerRadius: 16))
            .accessibilityIdentifier(identifier)
    }
}

enum BridgeHelp {
    static let about = "HealthBridge 用于健康自我管理，不提供医疗诊断。仅从 Apple 健康读取所选数据，并发送到你配置的本地服务。"
    static let sync = "本地待上传：本机尚未送出的批次。\n服务待处理：服务已接收、尚未完成处理的任务。\n\nApp 在前台、手动操作或运行期间恢复网络时同步。服务状态在下次成功同步时更新；上传完成不代表服务处理完成。"
    static let reading = "仅从 Apple 健康读取，不写入或修改。\n\n“已请求读取”不代表已获允许。未读到数据也不代表权限被拒绝。请在 Apple 健康中检查记录与读取设置。"
    static let selection = "活动：步数、活动能量、锻炼\n睡眠：时段与阶段\n心率：心率、静息心率、HRV\n身体：体重、BMI、体脂率\n\n至少选择一类。下一步由系统确认读取权限，不包含写入权限。"
    static let pairing = "本地服务需在同一网络，或通过已配置的 HTTPS Tailscale 地址可达。\n\n设备标识和密钥须与服务配置一致。密钥只保存在本机钥匙串，保存后不回显。有待上传或失败队列时不能更换设备标识。"
    static let pause = "暂停后停止新的采集与上传，已有队列保留；正在完成的请求可能仍会返回。恢复后可点击“立即同步”上传待传数据。"
}
