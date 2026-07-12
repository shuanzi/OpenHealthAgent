import SwiftUI

@main
struct HealthBridgeApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var model: AppModel

    @MainActor
    init() {
        let arguments = ProcessInfo.processInfo.arguments
        let stateName: String?
        if let marker = arguments.firstIndex(of: "--ui-test-state"),
           arguments.indices.contains(marker + 1) {
            stateName = arguments[marker + 1]
        } else {
            stateName = nil
        }
        _model = StateObject(
            wrappedValue: stateName.map(AppModel.uiTest(stateName:)) ?? .production()
        )
    }

    var body: some Scene {
        WindowGroup {
            RootView(model: model)
                .onAppear {
                    model.startNetworkMonitoring()
                    guard ProcessInfo.processInfo.arguments.contains("--ui-test-state") == false else {
                        return
                    }
                    Task { await model.syncOnForeground() }
                }
                .onDisappear { model.stopNetworkMonitoring() }
        }
        .onChange(of: scenePhase) { _, newPhase in
            guard newPhase == .active,
                  ProcessInfo.processInfo.arguments.contains("--ui-test-state") == false else {
                return
            }
            Task { await model.syncOnForeground() }
        }
    }
}
