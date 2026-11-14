import Foundation
import RelaySecurity

public struct PhoneResultSnapshot: Equatable, Sendable {
    public enum Availability: Equatable, Sendable {
        case noResult, waiting, ready, unavailable, authorizationDenied
    }

    public let availability: Availability
    public let latest: RelayResultBody?
    public let expiresAt: Date?
    public let waitingForMoreRecent: Bool

    public init(availability: Availability, latest: RelayResultBody?, expiresAt: Date?, waitingForMoreRecent: Bool) {
        self.availability = availability
        self.latest = latest
        self.expiresAt = expiresAt
        self.waitingForMoreRecent = waitingForMoreRecent
    }
}

/// Purely local A2 linkage and one encrypted result, serialized by PhoneOutbox.
/// No upload payload, result plaintext, or key is persisted here.
struct PhoneResultStore {
    struct Anchor: Codable, Equatable {
        let binding: RelayResultBinding
        let confirmedAt: Date
        let order: Int
        var validUntil: Date { confirmedAt.addingTimeInterval(7 * 24 * 60 * 60) }

        func isCurrent(at now: Date) -> Bool {
            !isExpired(at: now) && confirmedAt <= now
        }

        func isExpired(at now: Date) -> Bool {
            now >= validUntil
        }
    }

    struct Cache: Codable {
        let anchor: Anchor
        let bytes: Data
        let expiresAt: Date
    }

    struct State: Codable {
        var anchors: [Anchor] = []
        var newestOrder = 0
        var displayedOrder = 0
        var displayedCommitID: String?
        var cache: Cache?
    }

    private let files: PhoneFiles
    private static let sizeLimit = 32 * 1024

    init(root: URL, hooks: PhoneFiles.Hooks) {
        files = PhoneFiles(root: root, hooks: hooks)
    }

    private func name(for pairing: PhonePairing) -> String {
        [pairing.warehouseID, pairing.deviceID, pairing.epoch].joined(separator: ".") + ".plist"
    }

    func load(for pairing: PhonePairing, now: Date) throws -> State {
        guard let bytes = try files.read(name(for: pairing), limit: Self.sizeLimit) else { return State() }
        var state: State
        do {
            state = try PropertyListDecoder().decode(State.self, from: bytes)
        } catch {
            throw PhoneOutboxError.storageUnavailable
        }
        let lineage = state.anchors + (state.cache.map { [$0.anchor] } ?? [])
        guard state.anchors.count <= 16, state.displayedOrder >= 0, state.newestOrder >= state.displayedOrder,
              (state.displayedOrder == 0) == (state.displayedCommitID == nil),
              lineage.allSatisfy({ anchor in
                  anchor.order > 0 && anchor.order <= state.newestOrder &&
                  anchor.binding.warehouseID == pairing.warehouseID && anchor.binding.deviceID == pairing.deviceID &&
                  anchor.binding.epoch == pairing.epoch && RelayEnvelope.validUUID(anchor.binding.envelopeID)
              }),
              state.cache.map({ $0.anchor.order == state.displayedOrder &&
                  $0.anchor.binding.commitID == state.displayedCommitID &&
                  (1...RelayResultEnvelope.maxBytes).contains($0.bytes.count) }) ?? true else {
            throw PhoneOutboxError.storageUnavailable
        }
        let stale = state.anchors.contains { $0.isExpired(at: now) }
        let expired = state.cache.map { now >= $0.expiresAt || $0.anchor.isExpired(at: now) } ?? false
        if stale || expired {
            state.anchors.removeAll { $0.isExpired(at: now) }
            if expired { state.cache = nil }
            try save(state, for: pairing)
        }
        return state
    }

    func record(_ binding: RelayResultBinding, confirmedAt: Date, for pairing: PhonePairing, now: Date) throws {
        var state = try load(for: pairing, now: now)
        guard !state.anchors.contains(where: { $0.binding == binding }) else { return }
        guard confirmedAt <= now, now.timeIntervalSince(confirmedAt) < 7 * 24 * 60 * 60 else { return }
        let order: Int
        if let prior = state.anchors.first(where: { $0.binding.commitID == binding.commitID }) {
            order = prior.order
        } else if state.displayedCommitID == binding.commitID {
            order = state.displayedOrder
        } else {
            guard state.newestOrder < Int.max else { throw PhoneOutboxError.storageUnavailable }
            state.newestOrder += 1
            order = state.newestOrder
        }
        state.anchors.append(Anchor(binding: binding, confirmedAt: confirmedAt, order: order))
        state.anchors = Array(state.anchors.sorted {
            ($0.order, $0.confirmedAt, $0.binding.envelopeID) > ($1.order, $1.confirmedAt, $1.binding.envelopeID)
        }.prefix(16))
        try save(state, for: pairing)
    }

    func save(_ state: State, for pairing: PhonePairing) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let bytes = try encoder.encode(state)
        guard bytes.count <= Self.sizeLimit else { throw PhoneOutboxError.storageUnavailable }
        try files.discardInterruptedWrites()
        try files.write(bytes, to: name(for: pairing))
    }

    func clearCache(for pairing: PhonePairing, now: Date) throws {
        var state = try load(for: pairing, now: now)
        guard state.cache != nil else { return }
        state.cache = nil
        try save(state, for: pairing)
    }

    func markDenied(for pairing: PhonePairing) throws {
        try files.discardInterruptedWrites()
        try files.write(Data([1]), to: name(for: pairing) + ".denied")
    }

    func isDenied(for pairing: PhonePairing) throws -> Bool {
        try files.read(name(for: pairing) + ".denied", limit: 1) != nil
    }

    func clearDenial(for pairing: PhonePairing) throws {
        try files.remove(name(for: pairing) + ".denied")
    }

    func delete(for pairing: PhonePairing) throws {
        try files.discardInterruptedWrites()
        try files.remove(name(for: pairing))
        try clearDenial(for: pairing)
    }
}
