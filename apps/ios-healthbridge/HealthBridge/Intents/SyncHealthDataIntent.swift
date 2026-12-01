import AppIntents

struct SyncHealthDataIntent: AppIntent {
    static let title: LocalizedStringResource = "同步健康数据"
    static let description = IntentDescription("读取最新 Apple Health 数据并加密上传至家庭健康仓库")
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let message = await ProtectedAppHost.shared.syncFromShortcut()
        return .result(dialog: "\(message)")
    }
}

struct HealthBridgeShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: SyncHealthDataIntent(),
            phrases: ["用 \(.applicationName) 同步健康数据"],
            shortTitle: "同步健康数据",
            systemImageName: "heart.text.square"
        )
    }
}
