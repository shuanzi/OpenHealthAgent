import Foundation

/// A bounded view of a complete in-memory response. No rows are discarded.
public struct LocalPage<Item> {
    public let items: [Item]
    public let number: Int
    public let count: Int
    public let total: Int
    public let range: Range<Int>

    public init(_ items: [Item], page: Int = 1, size: Int) {
        let size = max(1, size)
        total = items.count
        count = max(1, (items.count + size - 1) / size)
        number = min(max(1, page), count)
        let start = min(items.count, (number - 1) * size)
        range = start..<min(items.count, start + size)
        self.items = Array(items[range])
    }

    public var label: String {
        total == 0 ? "第 1 / 1 页 · 0 条" : "第 \(number) / \(count) 页 · \(range.lowerBound + 1)–\(range.upperBound) / \(total) 条"
    }
}

public enum ExperimentListFilter: String, CaseIterable, Identifiable, Sendable {
    case all = "全部", active = "活跃", archived = "已归档"
    public var id: String { rawValue }
    public func matches(_ item: HabitExperiment) -> Bool {
        switch self {
        case .all: true
        case .active: item.status == .active || item.status == .paused
        case .archived: item.status == .archived
        }
    }
}

public struct MemoryEntryPresentation: Identifiable, Sendable {
    public var id: String { entry.id }
    public let entry: MemoryEntry
    public let section: String
    public let expired: Bool
    public let expiresSoon: Bool
    public var isProposal: Bool { entry.status == "proposed" && entry.docType == "active_context" }
}

public struct MemoryPresentation: Sendable {
    public let profile: [MemoryEntryPresentation]
    public let context: [MemoryEntryPresentation]
    public let pendingCount: Int
    public let day: String

    public init(_ memory: PersonalMemoryResponse?, day: String) {
        self.day = day
        let soon = LocalDay.adding(3, to: day) ?? day
        func prepare(_ doc: MemoryDocument?, order: [String]) -> [MemoryEntryPresentation] {
            let sections = doc?.sections ?? [:]
            let keys = order + sections.keys.filter { !order.contains($0) }.sorted()
            let entries = keys.flatMap { key in (sections[key] ?? []).map { (key, $0) } }
                + (doc?.unsectionedEntries ?? []).map { ("unsectioned", $0) }
            return entries.map { key, entry in
                MemoryEntryPresentation(entry: entry, section: key,
                    expired: entry.expiresAt.map { $0 < day } ?? false,
                    expiresSoon: entry.expiresAt.map { $0 <= soon } ?? false)
            }
        }
        profile = prepare(memory?.profile, order: ["goals", "lifestyle", "preferences", "health_context", "guardrails"])
        context = prepare(memory?.activeContext, order: ["events", "mood", "proposed"])
        pendingCount = context.count { $0.entry.status == "proposed" && !$0.expired }
    }
}

public struct RecordJSONField: Identifiable, Sendable {
    public var id: String { key }
    public let key: String
    public let text: String
}
