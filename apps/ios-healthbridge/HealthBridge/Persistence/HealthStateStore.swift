import Foundation
import HealthKit

struct HealthStateChange {
    let typeIdentifier: String
    let anchor: HKQueryAnchor?
    let snapshots: [HealthObjectSnapshot]
    let removedUUIDs: Set<UUID>
}

enum HealthStateCheckpointError: Error {
    case invalidAnchorData
}

extension HealthStateCheckpoint {
    init(changes: [HealthStateChange]) throws {
        self.init(
            changes: try changes.map { change in
                Change(
                    typeIdentifier: change.typeIdentifier,
                    anchorData: try change.anchor.map {
                        try NSKeyedArchiver.archivedData(
                            withRootObject: $0,
                            requiringSecureCoding: true
                        )
                    },
                    snapshots: change.snapshots,
                    removedUUIDs: change.removedUUIDs
                )
            }
        )
    }

    func stateChanges() throws -> [HealthStateChange] {
        try changes.map { change in
            let anchor: HKQueryAnchor?
            if let anchorData = change.anchorData {
                guard let decodedAnchor = try NSKeyedUnarchiver.unarchivedObject(
                    ofClass: HKQueryAnchor.self,
                    from: anchorData
                ) else {
                    throw HealthStateCheckpointError.invalidAnchorData
                }
                anchor = decodedAnchor
            } else {
                anchor = nil
            }
            return HealthStateChange(
                typeIdentifier: change.typeIdentifier,
                anchor: anchor,
                snapshots: change.snapshots,
                removedUUIDs: change.removedUUIDs
            )
        }
    }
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

    func removeAll() throws {
        if FileManager.default.fileExists(atPath: file.path) {
            try FileManager.default.removeItem(at: file)
        }
        for leftover in try FileManager.default.contentsOfDirectory(
            at: file.deletingLastPathComponent(), includingPropertiesForKeys: nil
        ) where leftover.lastPathComponent.hasPrefix(".health-state.json.") && leftover.pathExtension == "tmp" {
            try FileManager.default.removeItem(at: leftover)
        }
        state = PersistedState()
    }

    func clearAnchors() throws {
        var next = state
        next.anchors = [:]
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try protectedFileStore.write(try encoder.encode(next), to: file)
        state = next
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

    func commit(checkpoint: HealthStateCheckpoint) throws {
        try commit(changes: checkpoint.stateChanges())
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
