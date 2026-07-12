import Foundation

struct OutboxUploadOutcome: Equatable, Sendable {
    var attemptedCount = 0
    var sentCount = 0
    var failureCategories: [OutboxFailureCategory] = []
    var stoppedEarly = false

    var firstFailure: OutboxFailureCategory? {
        failureCategories.first(where: { category in
            category == .contract || category == .pairing || category == .conflict
        }) ?? failureCategories.first
    }
}

actor OutboxUploader {
    private let store: FileOutboxStore
    private let client: HealthServerClient
    private let timestampSource: () -> Int
    private let shouldContinue: @Sendable () -> Bool
    private var uploadInProgress = false

    init(
        store: FileOutboxStore,
        client: HealthServerClient,
        timestampSource: @escaping () -> Int = { Int(Date().timeIntervalSince1970) },
        shouldContinue: @escaping @Sendable () -> Bool = { true }
    ) {
        self.store = store
        self.client = client
        self.timestampSource = timestampSource
        self.shouldContinue = shouldContinue
    }

    @discardableResult
    func uploadEligible(now: Date) async throws -> OutboxUploadOutcome {
        guard !uploadInProgress else {
            return OutboxUploadOutcome()
        }
        uploadInProgress = true
        defer { uploadInProgress = false }

        let eligibleIDs = await store.eligibleItemIDs(now: now)
        var outcome = OutboxUploadOutcome()
        for id in eligibleIDs {
            try Task.checkCancellation()
            guard shouldContinue() else {
                outcome.stoppedEarly = true
                break
            }
            var item = try await store.item(id)
            if item.state == .failed {
                try await store.retry(id, now: now)
                item = try await store.item(id)
            }
            outcome.attemptedCount += 1

            let prepared: PreparedOutboxUpload
            do {
                prepared = try await store.prepareUpload(
                    id,
                    nowTimestamp: timestampSource()
                )
            } catch let error as OutboxStoreError {
                guard case .timestampCollision = error else {
                    throw error
                }
                try await store.markFailed(
                    id,
                    category: .timestampCollision,
                    retryAt: now.addingTimeInterval(1)
                )
                outcome.failureCategories.append(.timestampCollision)
                continue
            }
            do {
                try await client.upload(
                    body: prepared.body,
                    batchID: prepared.batchID,
                    timestamp: prepared.timestamp
                )
                try Task.checkCancellation()
                try await store.markSent(id, at: now)
                outcome.sentCount += 1
            } catch let error as HealthServerClientError {
                let retryAt = error.isRetryable
                    ? now.addingTimeInterval(Self.retryDelay(attemptCount: item.attemptCount))
                    : nil
                try await store.markFailed(
                    id,
                    category: Self.outboxCategory(for: error.category),
                    retryAt: retryAt
                )
                outcome.failureCategories.append(Self.outboxCategory(for: error.category))
            }
        }
        return outcome
    }

    private static func retryDelay(attemptCount: Int) -> TimeInterval {
        guard attemptCount < 9 else {
            return 300
        }
        return TimeInterval(1 << max(0, attemptCount))
    }

    private static func outboxCategory(
        for category: ClientFailureCategory
    ) -> OutboxFailureCategory {
        switch category {
        case .network: .network
        case .timeout: .timeout
        case .server: .server
        case .contract: .contract
        case .pairing: .pairing
        case .conflict: .conflict
        case .timestampCollision: .timestampCollision
        }
    }
}
