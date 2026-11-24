import Foundation

actor FileOutboxStore {
    private let root: URL
    private let protectedFileStore = ProtectedFileStore()
    private var items: [UUID: OutboxItem]
    // A synchronous startup snapshot; later mode switches query localPendingCount() on the actor.
    nonisolated let initialPendingCount: Int

    init(root: URL) throws {
        let outboxRoot = root.appendingPathComponent("outbox", isDirectory: true)
        try ProtectedFileStore.ensureDirectory(outboxRoot)
        self.root = outboxRoot
        let loaded = try Self.loadItems(from: outboxRoot)
        items = loaded
        initialPendingCount = loaded.values.filter { $0.state != .sent }.count
    }

    func removeAll() throws {
        for file in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
            try FileManager.default.removeItem(at: file)
        }
        items.removeAll()
    }

    func enqueue(_ batch: IngestBatch, now: Date = Date()) throws -> UUID {
        try enqueue(batch: batch, checkpoint: nil, now: now)
    }

    func enqueue(
        batch: IngestBatch,
        checkpoint: HealthStateCheckpoint,
        now: Date = Date()
    ) throws -> UUID {
        try enqueue(batch: batch, checkpoint: Optional(checkpoint), now: now)
    }

    private func enqueue(
        batch: IngestBatch,
        checkpoint: HealthStateCheckpoint?,
        now: Date
    ) throws -> UUID {
        let id = UUID()
        let item = OutboxItem(
            id: id,
            batch: batch,
            checkpoint: checkpoint,
            state: .pending,
            createdAt: now,
            attemptCount: 0,
            lastAttemptTimestamp: nil,
            nextRetryAt: nil,
            failureCategory: nil,
            sentAt: nil
        )
        try persist(item)
        items[id] = item
        return id
    }

    func checkpointedItemIDs() -> [UUID] {
        items.values
            .filter { $0.checkpoint != nil }
            .sorted(by: Self.createdOrder)
            .map(\.id)
    }

    func checkpoint(for id: UUID) throws -> HealthStateCheckpoint? {
        try item(id).checkpoint
    }

    func markCheckpointCommitted(_ id: UUID) throws {
        var item = try item(id)
        guard item.checkpoint != nil else {
            return
        }
        item.checkpoint = nil
        if item.state == .sent {
            item.batch = Self.metadataOnlyBatch(from: item.batch)
        }
        try persist(item)
        items[id] = item
    }

    func item(_ id: UUID) throws -> OutboxItem {
        guard let item = items[id] else {
            throw OutboxStoreError.itemNotFound(id)
        }
        return item
    }

    func body(for id: UUID) throws -> Data {
        try Self.makeEncoder().encode(item(id).batch)
    }

    func prepareUpload(_ id: UUID, nowTimestamp: Int) throws -> PreparedOutboxUpload {
        var item = try item(id)
        guard item.state == .pending else {
            throw OutboxStoreError.invalidTransition(from: item.state, to: .pending)
        }
        if let lastAttempt = item.lastAttemptTimestamp, nowTimestamp <= lastAttempt {
            throw OutboxStoreError.timestampCollision(
                now: nowTimestamp,
                lastAttempt: lastAttempt
            )
        }
        let body = try Self.makeEncoder().encode(item.batch)
        item.lastAttemptTimestamp = nowTimestamp
        try persist(item)
        items[id] = item
        return PreparedOutboxUpload(
            body: body,
            batchID: item.batch.batchID,
            timestamp: nowTimestamp
        )
    }

    func eligibleItemIDs(now: Date) -> [UUID] {
        items.values
            .filter { item in
                switch item.state {
                case .pending:
                    return true
                case .failed:
                    guard let retryAt = item.nextRetryAt else {
                        return false
                    }
                    return retryAt <= now
                case .sent:
                    return false
                }
            }
            .sorted(by: Self.createdOrder)
            .map(\.id)
    }

    func failedItemCategories() throws -> [OutboxFailureCategory] {
        try items.values
            .filter { $0.state == .failed }
            .sorted(by: Self.createdOrder)
            .map { item in
                guard let category = item.failureCategory else {
                    throw OutboxStoreError.missingFailureCategory(item.id)
                }
                return category
            }
    }

    func localPendingCount() -> Int {
        items.values.filter { $0.state != .sent }.count
    }

    func pendingDeviceIDs() -> Set<String> {
        Set(items.values.filter { $0.state != .sent }.map { $0.batch.deviceID })
    }

    func retryAllFailed() throws {
        let failedIDs = items.values.filter { $0.state == .failed }.map(\.id)
        for id in failedIDs {
            var item = try item(id)
            item.state = .pending
            item.nextRetryAt = nil
            item.failureCategory = nil
            try persist(item)
            items[id] = item
        }
    }

    func retryScheduledFailures() throws {
        let retryableIDs = items.values.filter { item in
            guard item.state == .failed, item.nextRetryAt != nil else {
                return false
            }
            switch item.failureCategory {
            case .network, .timeout, .server, .timestampCollision:
                return true
            case .contract, .pairing, .conflict, nil:
                return false
            }
        }.map(\.id)
        for id in retryableIDs {
            var item = try item(id)
            item.state = .pending
            item.nextRetryAt = nil
            item.failureCategory = nil
            try persist(item)
            items[id] = item
        }
    }

    func markFailed(
        _ id: UUID,
        category: OutboxFailureCategory,
        retryAt: Date?
    ) throws {
        var item = try item(id)
        guard item.state == .pending else {
            throw OutboxStoreError.invalidTransition(from: item.state, to: .failed)
        }
        item.state = .failed
        item.attemptCount += 1
        item.nextRetryAt = retryAt
        item.failureCategory = category
        try persist(item)
        items[id] = item
    }

    func retry(_ id: UUID, now: Date) throws {
        var item = try item(id)
        guard item.state == .failed else {
            throw OutboxStoreError.invalidTransition(from: item.state, to: .pending)
        }
        if let retryAt = item.nextRetryAt, now < retryAt {
            throw OutboxStoreError.retryNotReady(retryAt)
        }
        item.state = .pending
        item.nextRetryAt = nil
        item.failureCategory = nil
        try persist(item)
        items[id] = item
    }

    func markSent(_ id: UUID, at sentAt: Date = Date()) throws {
        var item = try item(id)
        guard item.state == .pending else {
            throw OutboxStoreError.invalidTransition(from: item.state, to: .sent)
        }
        item.state = .sent
        item.sentAt = sentAt
        item.nextRetryAt = nil
        item.failureCategory = nil
        if item.checkpoint == nil {
            item.batch = Self.metadataOnlyBatch(from: item.batch)
        }
        try persist(item)
        items[id] = item
    }

    private func persist(_ item: OutboxItem) throws {
        let data = try Self.makeEncoder().encode(item)
        try protectedFileStore.write(data, to: Self.file(for: item.id, root: root))
    }

    private static func createdOrder(_ lhs: OutboxItem, _ rhs: OutboxItem) -> Bool {
        if lhs.createdAt != rhs.createdAt {
            return lhs.createdAt < rhs.createdAt
        }
        return lhs.id.uuidString < rhs.id.uuidString
    }

    private static func metadataOnlyBatch(from batch: IngestBatch) -> IngestBatch {
        IngestBatch(
            deviceID: batch.deviceID,
            batchID: batch.batchID,
            sentAt: batch.sentAt,
            source: batch.source,
            samples: [],
            workouts: [],
            sleepSegments: []
        )
    }

    private static func loadItems(from root: URL) throws -> [UUID: OutboxItem] {
        let files = try FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )
        let decoder = makeDecoder()
        return try files
            .filter { $0.pathExtension == "json" }
            .reduce(into: [:]) { loaded, file in
                let item = try decoder.decode(OutboxItem.self, from: Data(contentsOf: file))
                loaded[item.id] = item
            }
    }

    private static func file(for id: UUID, root: URL) -> URL {
        root.appendingPathComponent("\(id.uuidString).json")
    }

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    private static func makeDecoder() -> JSONDecoder {
        JSONDecoder()
    }
}
