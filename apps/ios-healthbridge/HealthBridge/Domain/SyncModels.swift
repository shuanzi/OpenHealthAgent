import Foundation

enum OutboxState: String, Codable, Equatable {
    case pending
    case failed
    case sent
}

enum OutboxFailureCategory: String, Codable, Equatable, Sendable {
    case network
    case timeout
    case server
    case contract
    case pairing
    case conflict
    case timestampCollision = "timestamp_collision"
}

enum ClientFailureCategory: String, Equatable, Sendable {
    case network
    case timeout
    case server
    case contract
    case pairing
    case conflict
    case timestampCollision = "timestamp_collision"
}

struct HealthServerClientError: Error, Equatable, CustomStringConvertible, LocalizedError {
    let category: ClientFailureCategory
    let isRetryable: Bool

    var description: String {
        "health-server request failed: \(category.rawValue)"
    }

    var errorDescription: String? {
        description
    }
}

struct ServerSyncStatus: Codable, Equatable, Sendable {
    let deviceID: String
    let lastBatchAt: String?
    let lastSuccessAt: String?
    let serverProcessingBacklogCount: Int
    let serverStatus: String

    enum CodingKeys: String, CodingKey {
        case deviceID = "device_id"
        case lastBatchAt = "last_batch_at"
        case lastSuccessAt = "last_success_at"
        case serverProcessingBacklogCount = "pending_outbox_count"
        case serverStatus = "server_status"
    }
}

enum OutboxStoreError: Error, Equatable {
    case itemNotFound(UUID)
    case invalidTransition(from: OutboxState, to: OutboxState)
    case missingFailureCategory(UUID)
    case retryNotReady(Date)
    case timestampCollision(now: Int, lastAttempt: Int)
}

struct PreparedOutboxUpload: Equatable, Sendable {
    let body: Data
    let batchID: String
    let timestamp: Int
}

struct OutboxItem: Codable, Equatable {
    let id: UUID
    var batch: IngestBatch
    var checkpoint: HealthStateCheckpoint? = nil
    var state: OutboxState
    let createdAt: Date
    var attemptCount: Int
    var lastAttemptTimestamp: Int? = nil
    var nextRetryAt: Date?
    var failureCategory: OutboxFailureCategory?
    var sentAt: Date?
}

struct HealthStateCheckpoint: Codable, Equatable {
    struct Change: Codable, Equatable {
        let typeIdentifier: String
        let anchorData: Data?
        let snapshots: [HealthObjectSnapshot]
        let removedUUIDs: Set<UUID>
    }

    let changes: [Change]
}

enum HealthObjectPayload: Codable, Equatable {
    case sample(HealthSamplePayload)
    case workout(WorkoutPayload)
    case sleepSegment(SleepSegmentPayload)
}

struct HealthObjectSnapshot: Codable, Equatable {
    let uuid: UUID
    let typeIdentifier: String
    let payload: HealthObjectPayload
}
