import Foundation
import OSLog

// One instance per invocation, including rejected invocations. Only fixed codes and counters
// are serializable. Never persist HealthKit types, identifiers, messages or transport bodies.
final class SyncLogEntry: Codable, Identifiable {
    enum Source: String, Codable {
        case healthKitObserver = "healthkit_observer", shortcut, foreground, manual
        case networkRestored = "network_restored", receiptPoll = "receipt_poll", retry
        case backgroundAppRefresh = "background_app_refresh"
        case refreshRequest = "refresh_request"
        case sceneBackground = "scene_background"
        case registration, processLaunch = "process_launch", unlockRecovery = "unlock_recovery"

        init(_ trigger: BackgroundSyncTrigger) {
            switch trigger {
            case .healthKitObserver: self = .healthKitObserver
            case .shortcut: self = .shortcut
            case .backgroundAppRefresh: self = .backgroundAppRefresh
            case .unlockRecovery: self = .unlockRecovery
            }
        }
    }

    enum Status: String, Codable {
        case completed, skippedLocked = "skipped_locked", skippedBusy = "skipped_busy"
        case skippedIneligible = "skipped_ineligible", interrupted, failed
        case paused, rateLimited = "rate_limited", paced

        init(_ status: BackgroundSyncOutcome.Status) {
            switch status {
            case .completed: self = .completed
            case .skippedLocked: self = .skippedLocked
            case .skippedBusy: self = .skippedBusy
            case .skippedIneligible: self = .skippedIneligible
            case .interrupted: self = .interrupted
            case .failed: self = .failed
            }
        }
    }

    enum RegistrationError: String, Codable, Comparable {
        case authorization, locked, unavailable, other
        static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    enum AppState: String, Codable { case active, inactive, background, unknown }

    let startedAt: Date
    let source: Source
    let startedInForeground: Bool
    var status: Status = .interrupted
    var elapsedMS = 0
    var requests = 0
    var uploads = 0
    var accepted = 0
    var confirmed = 0
    var pending: Int?
    var awaiting: Int?
    var attention: Int?
    var hasResidualWork: Bool?
    var refreshRegistered: Bool?
    var registered: Int?
    var registrationFailures: Int?
    var registrationErrors: [RegistrationError]?
    var observerCallbacks: Int?
    var busySource: Source?
    var appState: AppState?
    var foregroundSeen: Bool?
    var mountedObservers: Int?
    var lowPowerMode: Bool?
    var refreshAvailable: Bool?
    var protectedDataAvailable: Bool?
    // Transient progress for distinguishing an interrupted read from a locked launch.
    var startedCollection = false

    private enum CodingKeys: String, CodingKey {
        case startedAt, source, startedInForeground, status, elapsedMS, requests, uploads
        case accepted, confirmed, pending, awaiting, attention, hasResidualWork
        case mountedObservers, lowPowerMode, refreshAvailable, protectedDataAvailable
        case refreshRegistered, registered, registrationFailures, registrationErrors, observerCallbacks, busySource, appState, foregroundSeen
    }

    init(source: Source, startedInForeground: Bool) {
        startedAt = Date()
        self.source = source
        self.startedInForeground = startedInForeground
    }
}

@MainActor
final class SyncJournal {
    private static let limit = 100
    private let root: () throws -> URL
    private let logger = Logger(subsystem: "local.openhealthagent.HealthBridge", category: "BackgroundSync")
    private var buffered: [SyncLogEntry] = []
    private(set) var generation = 0

    init(root: @escaping () throws -> URL) { self.root = root }

    func fileURL() throws -> URL {
        try root().appendingPathComponent("Diagnostics", isDirectory: true).appendingPathComponent("sync.json")
    }

    func read() throws -> [SyncLogEntry] {
        let url = try fileURL()
        let data: Data
        do { data = try Data(contentsOf: url) }
        catch CocoaError.fileReadNoSuchFile { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode([SyncLogEntry].self, from: data)
    }

    func append(_ entry: SyncLogEntry, available: Bool) {
        entry.elapsedMS = max(0, Int(Date().timeIntervalSince(entry.startedAt) * 1_000))
        buffered.append(entry)
        if buffered.count > Self.limit { buffered.removeFirst() }
        if available { flush() }
    }

    // Lock-screen skips stay in RAM. No file lookup, downgraded protection or defaults fallback.
    func flush() {
        guard !buffered.isEmpty else { return }
        do {
            let previous: [SyncLogEntry]
            do { previous = try read() }
            catch is DecodingError {
                logger.warning("sync_journal_invalid_reset")
                previous = []
            }
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode((previous + buffered).suffix(Self.limit))
            let url = try fileURL()
            try ProtectedFileStore().write(data, to: url, permissions: 0o600)
            buffered.removeAll()
        } catch {
            logger.warning("sync_journal_write_deferred")
        }
    }

    func clear() throws {
        generation &+= 1
        buffered.removeAll()
        let directory = try fileURL().deletingLastPathComponent()
        do { try FileManager.default.removeItem(at: directory) }
        catch CocoaError.fileNoSuchFile { return }
    }
}
