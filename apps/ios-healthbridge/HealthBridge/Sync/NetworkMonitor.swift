import Foundation
import Network

final class NetworkMonitor {
    private let monitor: NWPathMonitor
    private let queue = DispatchQueue(label: "local.openhealthagent.HealthBridge.network")
    private var previousStatus: NWPath.Status?
    private var isRunning = false

    var onNetworkRestored: (@Sendable () -> Void)?

    init(monitor: NWPathMonitor = NWPathMonitor()) {
        self.monitor = monitor
    }

    func start() {
        guard !isRunning else { return }
        isRunning = true
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let wasUnavailable = previousStatus == .unsatisfied
                || previousStatus == .requiresConnection
            previousStatus = path.status
            if wasUnavailable, path.status == .satisfied {
                onNetworkRestored?()
            }
        }
        monitor.start(queue: queue)
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        monitor.pathUpdateHandler = nil
        monitor.cancel()
    }

    deinit {
        stop()
    }
}
