import Foundation

enum OutboxState: String, Codable, Equatable {
    case pending
    case failed
    case sent
}

enum OutboxFailureCategory: String, Codable, Equatable {
    case network
}

enum OutboxStoreError: Error, Equatable {
    case itemNotFound(UUID)
    case invalidTransition(from: OutboxState, to: OutboxState)
    case retryNotReady(Date)
}

struct OutboxItem: Codable, Equatable {
    let id: UUID
    var batch: IngestBatch
    var state: OutboxState
    let createdAt: Date
    var attemptCount: Int
    var nextRetryAt: Date?
    var failureCategory: OutboxFailureCategory?
    var sentAt: Date?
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
