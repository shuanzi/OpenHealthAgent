import Foundation
import HealthKit

struct HealthStateChange {
    let typeIdentifier: String
    let anchor: HKQueryAnchor?
    let snapshots: [HealthObjectSnapshot]
    let removedUUIDs: Set<UUID>
}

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
        try commit(
            changes: [
                HealthStateChange(
                    typeIdentifier: typeIdentifier,
                    anchor: anchor,
                    snapshots: snapshots,
                    removedUUIDs: removedUUIDs
                ),
            ]
        )
    }

    func commit(changes: [HealthStateChange]) throws {
        guard !changes.isEmpty else {
            return
        }

        var next = state
        for change in changes {
            if let anchor = change.anchor {
                next.anchors[change.typeIdentifier] = try NSKeyedArchiver.archivedData(
                    withRootObject: anchor,
                    requiringSecureCoding: true
                )
            } else {
                next.anchors.removeValue(forKey: change.typeIdentifier)
            }
            for snapshot in change.snapshots {
                next.snapshots[snapshot.uuid.uuidString] = snapshot
            }
            for uuid in change.removedUUIDs {
                next.snapshots.removeValue(forKey: uuid.uuidString)
            }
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
