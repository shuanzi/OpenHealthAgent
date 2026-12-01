import SwiftUI
import UIKit
import Combine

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
        _host = StateObject(wrappedValue: stateName.map { ProtectedAppHost(stateName: $0) } ?? .shared)
    }

    var body: some Scene {
        WindowGroup {
            RootView(model: host.model)
                .onAppear {
                    host.model.startNetworkMonitoring()
                }
                .onDisappear { host.model.stopNetworkMonitoring() }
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
    static let shared = ProtectedAppHost(stateName: nil)
    static let lockedSyncMessage = "受保护数据暂不可用，请解锁手机后重试同步。"
    @Published private(set) var model: AppModel
    let isFixture: Bool
    private let build: @MainActor () -> AppModel
    private let dataAvailable: @MainActor () -> Bool
    private var protectedDataObserver: AnyCancellable?
    init(stateName: String?, build: @escaping @MainActor () -> AppModel = { .production() },
         dataAvailable: @escaping @MainActor () -> Bool = { UIApplication.shared.isProtectedDataAvailable }) {
        isFixture = stateName != nil
        self.build = build
        self.dataAvailable = dataAvailable
        model = stateName.map(AppModel.uiTest(stateName:)) ?? build()
        if !isFixture {
            protectedDataObserver = NotificationCenter.default
                .publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)
                .sink { [weak self] _ in
                    Task { @MainActor in await self?.handleProtectedDataAvailable() }
                }
        }
    }

    func syncFromShortcut() async -> String {
        guard dataAvailable() else { return Self.lockedSyncMessage }
        reopenProtectedStores()
        let message = await model.syncFromShortcut()
        return dataAvailable() ? message : Self.lockedSyncMessage
    }

    private func handleProtectedDataAvailable() async {
        reopenProtectedStores()
        model.scheduleResultCacheExpiry()
        await model.retryRelayCollectionIfNeeded()
    }
    func reopenProtectedStores() {
        guard !isFixture, !model.isAvailable, dataAvailable() else { return }
        model.stopNetworkMonitoring()
        model = build()
        model.startNetworkMonitoring()
    }
}
