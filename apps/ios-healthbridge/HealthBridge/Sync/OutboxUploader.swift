import Foundation

actor OutboxUploader {
    private let store: FileOutboxStore
    private let client: HealthServerClient
    private var uploadInProgress = false

    init(store: FileOutboxStore, client: HealthServerClient) {
        self.store = store
        self.client = client
    }

    func uploadEligible(now: Date) async throws {
        guard !uploadInProgress else {
            return
        }
        uploadInProgress = true
        defer { uploadInProgress = false }

        let eligibleIDs = await store.eligibleItemIDs(now: now)
        for id in eligibleIDs {
            var item = try await store.item(id)
            if item.state == .failed {
                try await store.retry(id, now: now)
                item = try await store.item(id)
            }

            let body = try await store.body(for: id)
            do {
                try await client.upload(body: body, batchID: item.batch.batchID)
                try await store.markSent(id, at: now)
            } catch let error as HealthServerClientError {
                let retryAt = error.isRetryable
                    ? now.addingTimeInterval(Self.retryDelay(attemptCount: item.attemptCount))
                    : nil
                try await store.markFailed(
                    id,
                    category: Self.outboxCategory(for: error.category),
                    retryAt: retryAt
                )
            }
        }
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
