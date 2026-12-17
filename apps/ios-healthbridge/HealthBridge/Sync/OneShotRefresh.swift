import BackgroundTasks
import Foundation
import OSLog
import UIKit

protocol RefreshScheduling: Sendable {
    /// Returns false if an older request is already waiting. Never postpone it.
    func scheduleIfNeeded() async throws -> Bool
    func cancel() async
}

private actor SystemRefreshScheduler: RefreshScheduling {
    static let identifier = "local.openhealthagent.HealthBridge.recovery"

    func scheduleIfNeeded() async throws -> Bool {
        let scheduler = BGTaskScheduler.shared
        let pending = await scheduler.pendingTaskRequests()
        guard !pending.contains(where: { $0.identifier == Self.identifier }) else { return false }
        let request = BGAppRefreshTaskRequest(identifier: Self.identifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        #if compiler(>=6.4)
        if #available(iOS 27.0, *) {
            try await scheduler.submitTaskRequest(request)
            return true
        }
        #endif
        try scheduler.submit(request)
        return true
    }

    func cancel() async {
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.identifier)
    }
}

@MainActor
final class OneShotRefresh {
    private let scheduler: any RefreshScheduling
    private var update: Task<Void, Never>?
    private var revision = 0
    private enum Submission { case submitted, existing, failed }
    private var receipt: (@MainActor (Submission) -> Void)?

    private let backgroundTasks: (any BackgroundTaskControlling)?
    private var lease = UIBackgroundTaskIdentifier.invalid

    init(scheduler: any RefreshScheduling, backgroundTasks: (any BackgroundTaskControlling)? = nil) {
        self.scheduler = scheduler
        self.backgroundTasks = backgroundTasks
    }

    static func install(on host: ProtectedAppHost) {
        let registered = BGTaskScheduler.shared.register(
            forTaskWithIdentifier: SystemRefreshScheduler.identifier, using: .main
        ) { [weak host] task in
            MainActor.assumeIsolated {
                guard let host, let refresh = task as? BGAppRefreshTask else {
                    task.setTaskCompleted(success: false)
                    return
                }
                let work = host.startRefresh { success in refresh.setTaskCompleted(success: success) }
                refresh.expirationHandler = { work.cancel() }
            }
        }
        if registered {
            host.refresh = OneShotRefresh(scheduler: SystemRefreshScheduler(),
                                          backgroundTasks: UIApplicationBackgroundTaskController())
        } else {
            Logger(subsystem: "local.openhealthagent.HealthBridge", category: "BackgroundSync")
                .error("background_refresh_registration_failed")
        }
    }

    // A pause or a completed foreground drain must also cancel a submit still in flight.
    func request(onExisting: (@MainActor () -> Void)? = nil, report: @escaping @MainActor (Bool) -> Void) {
        // Coalesce duplicate demand without dropping the first submission's receipt.
        // A joining shortcut may share this request only if the scheduler accepted it.
        if let first = receipt {
            if let onExisting {
                receipt = { result in
                    first(result)
                    if result != .failed { onExisting() }
                }
            }
            return
        }
        receipt = { result in
            switch result {
            case .submitted: report(true)
            case .failed: report(false)
            case .existing: onExisting?()
            }
        }
        enqueue(cancel: false)
    }

    func cancel() {
        receipt = nil
        enqueue(cancel: true)
    }

    private func endLease() {
        guard lease != .invalid else { return }
        backgroundTasks?.endBackgroundTask(lease)
        lease = .invalid
    }

    private func enqueue(cancel: Bool) {
        // The observer may release its own UIKit task immediately after requesting a refresh.
        // Protect the short scheduler handoff, never the wait for a future system wake.
        if let backgroundTasks, lease == .invalid {
            lease = backgroundTasks.beginBackgroundTask(withName: "HealthBridge.RefreshRequest") { [weak self] in
                Task { @MainActor in self?.endLease() }
            }
        }
        revision &+= 1
        let current = revision
        let previous = update
        update = Task { [self] in
            await previous?.value
            // A cancellation is a boundary even when another request follows immediately.
            if cancel {
                await scheduler.cancel()
            } else {
                guard current == revision else { return }
                let result: Submission
                do { result = try await scheduler.scheduleIfNeeded() ? .submitted : .existing }
                catch { result = .failed }
                guard current == revision else { return }
                let report = receipt
                receipt = nil
                report?(result)
            }
            guard current == revision else { return }
            update = nil
            endLease()
        }
    }

    func settle() async {
        if let update { _ = await BackgroundTaskWait.wait(for: update) }
    }
}
