import Foundation
import HealthKit

actor HealthStateStore {
    private struct PersistedState: Codable {
        var anchors: [String: Data] = [:]
        var snapshots: [String: HealthObjectSnapshot] = [:]
    }

    private let file: URL
    private let protectedFileStore: ProtectedFileStore
    private var state: PersistedState

    init(
        root: URL,
        protectedFileStore: ProtectedFileStore = ProtectedFileStore()
    ) throws {
        try ProtectedFileStore.ensureDirectory(root)
        file = root.appendingPathComponent("health-state.json")
        self.protectedFileStore = protectedFileStore
        if FileManager.default.fileExists(atPath: file.path) {
            state = try JSONDecoder().decode(
                PersistedState.self,
                from: Data(contentsOf: file)
            )
        } else {
            state = PersistedState()
        }
    }

    func commit(
        typeIdentifier: String,
        anchor: HKQueryAnchor?,
        snapshots: [HealthObjectSnapshot],
        removedUUIDs: Set<UUID> = []
    ) throws {
        var next = state
        if let anchor {
            next.anchors[typeIdentifier] = try NSKeyedArchiver.archivedData(
                withRootObject: anchor,
                requiringSecureCoding: true
            )
        } else {
            next.anchors.removeValue(forKey: typeIdentifier)
        }
        for snapshot in snapshots {
            next.snapshots[snapshot.uuid.uuidString] = snapshot
        }
        for uuid in removedUUIDs {
            next.snapshots.removeValue(forKey: uuid.uuidString)
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try protectedFileStore.write(try encoder.encode(next), to: file)
        state = next
    }

    func anchor(for typeIdentifier: String) throws -> HKQueryAnchor? {
        guard let data = state.anchors[typeIdentifier] else {
            return nil
        }
        return try NSKeyedUnarchiver.unarchivedObject(
            ofClass: HKQueryAnchor.self,
            from: data
        )
    }

    func snapshot(for uuid: UUID) throws -> HealthObjectSnapshot? {
        state.snapshots[uuid.uuidString]
    }
}
