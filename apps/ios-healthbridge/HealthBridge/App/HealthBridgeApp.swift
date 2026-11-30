import SwiftUI
import UIKit

@main
struct HealthBridgeApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var host: ProtectedAppHost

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
        _host = StateObject(wrappedValue: ProtectedAppHost(stateName: stateName))
    }

    var body: some Scene {
        WindowGroup {
            RootView(model: host.model)
                .onAppear {
                    host.model.startNetworkMonitoring()
                }
                .onDisappear { host.model.stopNetworkMonitoring() }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
                    host.reopenProtectedStores()
                    host.model.scheduleResultCacheExpiry()
                    Task { await host.model.retryRelayCollectionIfNeeded() }
                }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in
                    host.model.hideProcessingResults()
                    #if DEBUG
                    host.model.invalidateRM5USBCredential()
                    #endif
                }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
                    host.model.hideProcessingResults()
                    host.model.scheduleResultCacheExpiry()
                }
                .task(id: scenePhase) {
                    guard scenePhase == .active, !host.isFixture else { return }
                    while !Task.isCancelled {
                        do { try await Task.sleep(for: .seconds(60)) } catch { return }
                        guard UIApplication.shared.isProtectedDataAvailable else { continue }
                        await host.model.pollRelayReceipts()
                    }
                }
        }
        .onChange(of: scenePhase, initial: true) { _, newPhase in
            if newPhase != .active { host.model.hideProcessingResults() }
            guard newPhase == .active,
                  ProcessInfo.processInfo.arguments.contains("--ui-test-state") == false else {
                return
            }
            host.reopenProtectedStores()
            guard UIApplication.shared.isProtectedDataAvailable else { return }
            Task { await host.model.syncOnForeground() }
        }
    }
}


@MainActor
final class ProtectedAppHost: ObservableObject {
    @Published private(set) var model: AppModel
    let isFixture: Bool
    private let build: @MainActor () -> AppModel
    private let dataAvailable: @MainActor () -> Bool
    init(stateName: String?, build: @escaping @MainActor () -> AppModel = { .production() },
         dataAvailable: @escaping @MainActor () -> Bool = { UIApplication.shared.isProtectedDataAvailable }) {
        isFixture = stateName != nil
        self.build = build
        self.dataAvailable = dataAvailable
        model = stateName.map(AppModel.uiTest(stateName:)) ?? build()
    }
    func reopenProtectedStores() {
        guard !isFixture, !model.isAvailable, dataAvailable() else { return }
        model.stopNetworkMonitoring()
        model = build()
        model.startNetworkMonitoring()
    }
}
