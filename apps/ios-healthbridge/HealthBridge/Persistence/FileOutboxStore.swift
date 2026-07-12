import Foundation

actor FileOutboxStore {
    private let root: URL
    private let protectedFileStore = ProtectedFileStore()
    private var items: [UUID: OutboxItem]

    init(root: URL) throws {
        let outboxRoot = root.appendingPathComponent("outbox", isDirectory: true)
        try ProtectedFileStore.ensureDirectory(outboxRoot)
        self.root = outboxRoot
        items = try Self.loadItems(from: outboxRoot)
    }

    func enqueue(_ batch: IngestBatch, now: Date = Date()) throws -> UUID {
        let id = UUID()
        let item = OutboxItem(
            id: id,
            batch: batch,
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
        let timestamp: Int
        if let lastAttempt = item.lastAttemptTimestamp, nowTimestamp <= lastAttempt {
            guard lastAttempt < Int.max else {
                throw OutboxStoreError.timestampOutsideAllowedWindow(
                    now: nowTimestamp,
                    lastAttempt: lastAttempt
                )
            }
            timestamp = lastAttempt + 1
        } else {
            timestamp = nowTimestamp
        }
        let latestAllowed = nowTimestamp > Int.max - 300 ? Int.max : nowTimestamp + 300
        guard timestamp <= latestAllowed else {
            throw OutboxStoreError.timestampOutsideAllowedWindow(
                now: nowTimestamp,
                lastAttempt: item.lastAttemptTimestamp ?? timestamp
            )
        }
        let body = try Self.makeEncoder().encode(item.batch)
        item.lastAttemptTimestamp = timestamp
        try persist(item)
        items[id] = item
        return PreparedOutboxUpload(
            body: body,
            batchID: item.batch.batchID,
            timestamp: timestamp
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
            .sorted { lhs, rhs in
                if lhs.createdAt != rhs.createdAt {
                    return lhs.createdAt < rhs.createdAt
                }
                return lhs.id.uuidString < rhs.id.uuidString
            }
            .map(\.id)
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
        item.batch = IngestBatch(
            deviceID: item.batch.deviceID,
            batchID: item.batch.batchID,
            sentAt: item.batch.sentAt,
            source: item.batch.source,
            samples: [],
            workouts: [],
            sleepSegments: []
        )
        try persist(item)
        items[id] = item
    }

    private func persist(_ item: OutboxItem) throws {
        let data = try Self.makeEncoder().encode(item)
        try protectedFileStore.write(data, to: Self.file(for: item.id, root: root))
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
