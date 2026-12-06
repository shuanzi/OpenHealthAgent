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
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
                    host.model.hideProcessingResults()
                    host.model.scheduleResultCacheExpiry()
                }
                .modifier(RelayForegroundPolling(model: host.model, scenePhase: scenePhase, isFixture: host.isFixture))
        }
        .onChange(of: scenePhase, initial: true) { _, newPhase in
            host.setRelayForegroundActive(newPhase == .active)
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

struct RelayForegroundPolling: ViewModifier {
    @ObservedObject var model: AppModel
    let scenePhase: ScenePhase
    let isFixture: Bool

    func body(content: Content) -> some View {
        content.task(id: ForegroundPollSchedule(modelID: ObjectIdentifier(model), scenePhase: scenePhase,
            pacedUploadUntil: model.sessionProgress.pacedUploadUntil,
            rateLimitedUntil: model.sessionProgress.rateLimitedUntil)) {
            guard scenePhase == .active, !isFixture else { return }
            while !Task.isCancelled {
                let interval = model.nextForegroundPollInterval()
                if interval > 0 {
                    do { try await Task.sleep(for: .seconds(interval)) } catch { return }
                }
                guard !Task.isCancelled, UIApplication.shared.isProtectedDataAvailable else { continue }
                // A new deadline restarts the sleeper, not the pass that just published it.
                // Scene/protection changes cancel the model's actual collection/HTTP work.
                await Task { @MainActor in await model.foregroundPollWake() }.value
            }
        }
    }
}

struct ForegroundPollSchedule: Equatable {
    let modelID: ObjectIdentifier
    let scenePhase: ScenePhase
    let pacedUploadUntil: Date?
    let rateLimitedUntil: Date?
}


@MainActor
final class ProtectedAppHost: ObservableObject {
    static let shared = ProtectedAppHost(stateName: nil)
    static let lockedSyncMessage = "受保护数据暂不可用，请解锁手机后重试同步。"
    @Published private(set) var model: AppModel
    let isFixture: Bool
    private let build: @MainActor () -> AppModel
    private let dataAvailable: @MainActor () -> Bool
    private var relayForegroundActive = false
    private let protectedDataStopSignal = SyncPauseState()
    private var protectedDataObservers: Set<AnyCancellable> = []
    init(stateName: String?, build: @escaping @MainActor () -> AppModel = { .production() },
         dataAvailable: @escaping @MainActor () -> Bool = { UIApplication.shared.isProtectedDataAvailable }) {
        isFixture = stateName != nil
        self.build = build
        self.dataAvailable = dataAvailable
        model = stateName.map(AppModel.uiTest(stateName:)) ?? build()
        if !isFixture {
            model.useProtectedDataStopSignal(protectedDataStopSignal)
            model.setRelayForegroundActive(false)
            for (notification, stopped) in [
                (UIApplication.protectedDataWillBecomeUnavailableNotification, true),
                (UIApplication.protectedDataDidBecomeAvailableNotification, false)
            ] {
                let signal = protectedDataStopSignal
                NotificationCenter.default.publisher(for: notification)
                    .sink { [weak self] _ in
                        // The stop flag changes synchronously even without a window or MainActor access.
                        signal.setPaused(stopped)
                        Task { @MainActor in await self?.handleProtectedDataSignalChanged() }
                    }.store(in: &protectedDataObservers)
            }
        }
    }

    func syncFromShortcut() async -> String {
        guard dataAvailable(), !protectedDataStopSignal.isPaused() else { return Self.lockedSyncMessage }
        reopenProtectedStores()
        let message = await model.syncFromShortcut()
        return dataAvailable() && !protectedDataStopSignal.isPaused() ? message : Self.lockedSyncMessage
    }

    func setRelayForegroundActive(_ active: Bool) {
        relayForegroundActive = active
        model.setRelayForegroundActive(active)
    }

    private func handleProtectedDataSignalChanged() async {
        let available = dataAvailable() && !protectedDataStopSignal.isPaused()
        model.setRelayProtectedDataAvailable(available)
        if !available {
            #if DEBUG
            model.invalidateRM5USBCredential()
            #endif
            return
        }
        reopenProtectedStores()
        model.scheduleResultCacheExpiry()
        await model.retryRelayCollectionIfNeeded()
    }
    func reopenProtectedStores() {
        guard !isFixture, !model.isAvailable, dataAvailable(), !protectedDataStopSignal.isPaused() else { return }
        model.stopNetworkMonitoring()
        model = build()
        model.useProtectedDataStopSignal(protectedDataStopSignal)
        model.setRelayForegroundActive(relayForegroundActive)
        model.startNetworkMonitoring()
    }
}
