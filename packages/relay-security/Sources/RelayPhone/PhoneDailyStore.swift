import CryptoKit
import Foundation
import RelaySecurity

public struct DailyScope: Codable, Sendable, Equatable {
    public let groups: [String]
    public let days: Int
    public let briefs: Bool
    public let hideScores: Bool
    private enum CodingKeys: String, CodingKey { case groups, days, briefs, hideScores = "hide_scores" }
    public init(groups: [String], days: Int, briefs: Bool, hideScores: Bool) {
        self.groups = groups.sorted()
        self.days = days
        self.briefs = briefs
        self.hideScores = hideScores
    }

    var wire: [String:Any] { ["groups":groups, "days":days, "briefs":briefs, "hide_scores":hideScores] }
    var valid: Bool {
        !groups.isEmpty && groups == Set(groups).sorted() && (1...60).contains(days) &&
        Set(groups).isSubset(of: ["activity","body","sleep","heart","optionalEnhanced"]) &&
        (!briefs || (!hideScores && Set(groups) == ["activity","body","sleep","heart","optionalEnhanced"]))
    }
    func allowed(by other: DailyScope) -> Bool {
        valid && Set(groups).isSubset(of: other.groups) && days <= other.days &&
        (!briefs || other.briefs) && (!other.hideScores || hideScores)
    }
}

public struct DailyConfirmation: Codable, Sendable, Equatable {
    public let json: String
    public var code: String {
        let value = SHA256.hash(data: Data(json.utf8)).prefix(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        return String(format: "%06llu", value % 1_000_000)
    }
}

public enum DailyEnrollment: Equatable, Sendable {
    case pending(DailyConfirmation)
    case pendingFamily(DailyScope)
    case received(DailyScope)
    case denied
}

public struct DailySnapshot: Sendable {
    public let state: String
    public let projection: Data?
    public let expiresAt: Date?
    init(_ state: String, _ projection: Data? = nil, until: Date? = nil) {
        self.state = state
        self.projection = projection
        self.expiresAt = until
    }
}

struct DailyOffer {
    let scope: DailyScope
    let grant, signingID, digest: String
    let signing: Data
    init(_ text: String, pairing p: PhonePairing, now: Date) throws {
        let raw = Data(text.trimmingCharacters(in:.whitespacesAndNewlines).utf8)
        let obj = try CanonicalJSON.object(raw, limit:8192)
        guard Set(obj.keys) == ["protocol","grant_id","expires_at","relay_origin","warehouse_id","member_id",
                                "device_id","pairing_epoch","daily_signing_key_id","daily_signing_public","scope"],
              obj["protocol"] as? String == "oha-daily-offer-v1",
              let member = p.family?.memberID, obj["member_id"] as? String == member,
              obj["warehouse_id"] as? String == p.warehouseID, obj["device_id"] as? String == p.deviceID,
              obj["pairing_epoch"] as? String == p.epoch, obj["relay_origin"] as? String == p.origin.absoluteString,
              let grant = obj["grant_id"] as? String, RelayEnvelope.validUUID(grant),
              let sid = obj["daily_signing_key_id"] as? String, RelayEnvelope.validUUID(sid),
              ![p.recipientKeyID,p.receiptKeyID,p.deviceSigningKeyID,p.uploadKeyID].contains(sid),
              let expires = obj["expires_at"] as? Int, Double(expires) > now.timeIntervalSince1970,
              Double(expires) <= now.timeIntervalSince1970 + 900,
              let wire = obj["scope"] as? [String:Any] else { throw PhoneOutboxError.invalidPairing }
        scope = try JSONDecoder().decode(DailyScope.self, from: CanonicalJSON.encode(wire))
        signing = try RelayEnvelope.unbase64(obj["daily_signing_public"], length:32)
        try DailyEnvelope.validateSigningKey(signing)
        guard scope.valid, Set(wire.keys) == Set(scope.wire.keys),
              ![p.devicePublic,p.receiptPublic,p.recipientPublic].contains(signing) else {
            throw PhoneOutboxError.invalidPairing
        }
        self.grant = grant
        signingID = sid
        digest = PhoneRelayHTTP.digest(raw)
    }
}

/// Serialized by PhoneOutbox. The file contains public enrollment metadata, high-water marks
/// and authenticated ciphertext only. Keep the high-water marks across expiry and denial.
struct PhoneDailyStore {
    let files: PhoneFiles
    let keys: any PhoneKeyAccess
    private let name = "daily.plist"

    struct Slot: Codable {
        var high: DailyEnvelope.Reference?
        var blob: Data?
        var expires: Date?
        mutating func accept(_ envelope: DailyEnvelope, raw: Data) throws {
            if let high, envelope.reference.revision < high.revision ||
                (envelope.reference.revision == high.revision && envelope.reference != high) {
                throw RelayError.invalidProtocol
            }
            high = envelope.reference
            blob = raw
            expires = envelope.expiresAt
        }
    }

    struct State: Codable {
        let identifiers: [String:String]
        let member, offerDigest: String
        let signing: Data
        let confirmation: DailyConfirmation
        var scope: DailyScope
        var policy = 0
        var current = Slot()
        var history = Slot()
        var status = "waiting"
        var lastSeen: Date

        var recipientID: String { identifiers["daily_recipient_key_id"] ?? "" }
        var grant: String { identifiers["grant_id"] ?? "" }
        mutating func clear(_ reason: String) {
            current.blob = nil
            history.blob = nil
            status = reason
        }
    }

    func load(_ p: PhonePairing) throws -> State? {
        guard let raw = try files.read(name, limit: 1_048_576) else { return nil }
        let state = try PropertyListDecoder().decode(State.self, from:raw)
        guard state.identifiers["warehouse_id"] == p.warehouseID, state.identifiers["device_id"] == p.deviceID,
              state.identifiers["pairing_epoch"] == p.epoch, state.member == p.family?.memberID,
              state.scope.valid, RelayEnvelope.validUUID(state.recipientID) else { throw RelayError.invalidProtocol }
        return state
    }

    func save(_ state: State) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try files.write(encoder.encode(state), to:name)
    }

    func remove(_ p: PhonePairing) throws {
        guard p.family != nil, let state = try load(p) else { return }
        if p.family?.protocolVersion != nil {
            try files.write(Data(PhoneRelayHTTP.digest(Data(state.confirmation.json.utf8)).utf8), to: "family-consumed")
        }
        try keys.delete(warehouseID:p.warehouseID, purpose:.dailyRecipient, keyID:state.recipientID)
        try files.remove(name)
    }

    func accept(_ invitation: DailyOffer, scope: DailyScope, pairing p: PhonePairing,
                device: Curve25519.Signing.PrivateKey, now: Date, journalKey: Bool = false) throws -> DailyConfirmation {
        guard let member = p.family?.memberID, scope.allowed(by:invitation.scope) else {
            throw PhoneOutboxError.invalidPairing
        }
        if let state = try load(p) {
            guard state.offerDigest == invitation.digest, scope == state.scope else { throw PhoneOutboxError.invalidPairing }
            return state.confirmation
        }
        let key = Curve25519.KeyAgreement.PrivateKey()
        let rid = UUID().uuidString.lowercased()
        let ids = ["grant_id":invitation.grant,"daily_recipient_key_id":rid,"daily_signing_key_id":invitation.signingID,
                   "device_id":p.deviceID,"warehouse_id":p.warehouseID,"pairing_epoch":p.epoch]
        var obj: [String:Any] = ["protocol":"oha-daily-response-v1","grant_id":invitation.grant,
             "offer_sha256":invitation.digest,"device_id":p.deviceID,"pairing_epoch":p.epoch,
             "device_signing_key_id":p.deviceSigningKeyID,"daily_recipient_key_id":rid,
             "daily_recipient_public":RelayEnvelope.base64(key.publicKey.rawRepresentation),"scope":scope.wire]
        obj["proof"] = try RelayEnvelope.base64(device.signature(for:
            Data("OHA-DAILY-DEVICE-v1\n".utf8) + CanonicalJSON.encode(obj)))
        let confirmation = DailyConfirmation(json:String(decoding:try CanonicalJSON.encode(obj),as:UTF8.self))
        let state = State(identifiers:ids,member:member,offerDigest:invitation.digest,signing:invitation.signing,
                          confirmation:confirmation,scope:scope,lastSeen:now)
        // Setup journals the key reference before Keychain creation, so interrupted
        // candidates remain discoverable for cancellation and regeneration.
        if journalKey { try save(state) }
        do {
            try keys.saveNew(key.rawRepresentation,warehouseID:p.warehouseID,purpose:.dailyRecipient,keyID:rid)
            if !journalKey { try save(state) }
        } catch {
            try keys.delete(warehouseID:p.warehouseID,purpose:.dailyRecipient,keyID:rid)
            if journalKey { try files.remove(name) }
            throw error
        }
        return confirmation
    }

    private func open(_ raw: Data, slot: String, state: State, p: PhonePairing, now: Date) throws -> DailyEnvelope {
        let key = try keys.load(warehouseID:p.warehouseID,purpose:.dailyRecipient,keyID:state.recipientID)
        return try DailyEnvelope.open(raw,slot:slot,identifiers:state.identifiers,signing:state.signing,recipient:key,now:now)
    }

    func update(_ raw: Data, slot: String, state: inout State, p: PhonePairing, now: Date) throws {
        let item = try open(raw,slot:slot,state:state,p:p,now:now)
        guard item.policy >= state.policy, now >= state.lastSeen.addingTimeInterval(-300) else {
            throw RelayError.invalidProtocol
        }
        if item.policy > state.policy && state.policy != 0 {
            state.clear("updating")
            state.policy = item.policy
            try save(state)
        }
        let view = try DailyPayload(item, state:state, current:slot == "current")
        if slot == "current" {
            try state.current.accept(item,raw:raw)
            state.scope = view.scope
            state.policy = item.policy
            if let next = item.history, let highest = state.history.high,
               next.revision < highest.revision || (next.revision == highest.revision && next != highest) {
                throw RelayError.invalidProtocol
            }
            if item.history != state.history.high { state.history.blob = nil }
            state.status = "ready"
        } else {
            guard let current = state.current.blob, item.policy == state.policy else { throw RelayError.invalidProtocol }
            let today = try open(current,slot:"current",state:state,p:p,now:now)
            guard item.reference == today.history,
                  try DailyPayload(today,state:state,current:true).matches(view) else { throw RelayError.invalidProtocol }
            try state.history.accept(item,raw:raw)
        }
        state.lastSeen = max(now,state.lastSeen)
        try save(state)
    }

    func snapshot(_ p: PhonePairing, date: String, groups: Set<String>, hide: Bool,
                  now: Date) throws -> (DailySnapshot, needsHistory: Bool) {
        guard var state = try load(p) else { return (DailySnapshot("unavailable"),false) }
        guard let raw = state.current.blob else { return (DailySnapshot(state.status),false) }
        if now < state.lastSeen.addingTimeInterval(-300) || now >= (state.current.expires ?? .distantPast) {
            state.clear("expired")
            try save(state)
            return (DailySnapshot("expired"),false)
        }
        if now > state.lastSeen.addingTimeInterval(60) {
            state.lastSeen = now
            try save(state)
        }
        let current = try open(raw,slot:"current",state:state,p:p,now:now)
        guard current.policy == state.policy, current.reference == state.current.high else { throw RelayError.invalidProtocol }
        var payload = try DailyPayload(current,state:state,current:true)
        var expiry = current.expiresAt
        var weekRows = payload.week
        if date != payload.anchor {
            if date > payload.anchor { return (DailySnapshot("waiting"),false) }
            guard date >= payload.first else { return (DailySnapshot("empty"),false) }
            guard let ref = current.history else {
                switch payload.root["history_status"] as? String {
                case "pending": return (DailySnapshot("updating"),false)
                case "failed": return (DailySnapshot("historyFailed"),false)
                default: return (DailySnapshot("empty"),false)
                }
            }
            guard let blob = state.history.blob, ref == state.history.high else {
                return (DailySnapshot("updating"),true)
            }
            if now >= (state.history.expires ?? .distantPast) {
                state.history.blob = nil
                try save(state)
                return (DailySnapshot("expired"),true)
            }
            let history = try open(blob,slot:"history",state:state,p:p,now:now)
            let other = try DailyPayload(history,state:state,current:false)
            guard history.policy == current.policy, history.reference == ref, payload.matches(other) else {
                throw RelayError.invalidProtocol
            }
            // The Mac sends recent week rows only in current, including for yesterday.
            // Combine only after checking the exact signed reference and shared policy.
            weekRows = other.week + weekRows
            payload = other
            expiry = min(expiry,history.expiresAt)
        }
        guard let data = try payload.selected(date:date,groups:groups,hide:hide,weekRows:weekRows) else {
            return (DailySnapshot("empty"),false)
        }
        return (DailySnapshot("ready",data,until:expiry),false)
    }
}

/// Verify the encrypted member, calendar window and policy before replacing any slot.
private struct DailyPayload {
    typealias Row = [String:Any]
    let root: Row
    let days, week: [Row]
    let scope: DailyScope
    let anchor, first, timezone, algorithm: String
    let hidden: Bool

    init(_ item: DailyEnvelope, state: PhoneDailyStore.State, current: Bool) throws {
        let root = try JSONSerialization.jsonObject(with:item.projection) as? Row
        guard let root, root["schema"] as? String == "daily_projection_v1",
              root["member_id"] as? String == state.member,
              let anchor = root["as_of_date"] as? String, let algorithm = root["algorithm_version"] as? String,
              !algorithm.isEmpty, let timezone = root["timezone"] as? String, TimeZone(identifier:timezone) != nil,
              let hidden = root["hide_scores_mode"] as? Bool,
              let wire = root["scope"] as? Row, let days = root["days"] as? [Row],
              let week = root["week_rows"] as? [Row],
              let status = root["history_status"] as? String,
              ["available","empty","disabled","pending","failed"].contains(status) else {
            throw RelayError.invalidProtocol
        }
        let scope = try JSONDecoder().decode(DailyScope.self,from:JSONSerialization.data(withJSONObject:wire))
        guard scope.allowed(by:state.scope), !scope.hideScores || hidden else { throw RelayError.invalidProtocol }
        let format = Date.ISO8601FormatStyle().year().month().day()
        guard let d = try? format.parse(anchor), d.formatted(format) == anchor else { throw RelayError.invalidProtocol }
        let first = d.addingTimeInterval(-Double(scope.days-1)*86400).formatted(format)
        func validDate(_ value: String) -> Bool {
            guard first <= value, value <= anchor, let parsed = try? format.parse(value) else { return false }
            return parsed.formatted(format) == value
        }
        func validate(_ rows: [Row]) -> Bool {
            let dates = rows.compactMap { $0["local_date"] as? String }
            return dates.count == rows.count && dates.count <= scope.days && dates == Set(dates).sorted() &&
                dates.allSatisfy(validDate)
        }
        guard validate(days), validate(week),
              current ? (days.count == 1 && days[0]["local_date"] as? String == anchor) :
                days.allSatisfy({ $0["local_date"] as? String != anchor }) else { throw RelayError.invalidProtocol }
        for row in days {
            if let readiness = row["readiness"] as? Row, let series = readiness["series"] as? [Row] {
                let day = row["local_date"] as? String ?? ""
                guard series.count <= 7, series.allSatisfy({ point in
                    guard let date = point["date"] as? String else { return false }
                    return validDate(date) && date <= day
                }) else { throw RelayError.invalidProtocol }
            }
        }
        self.root = root
        self.scope = scope
        self.days = days
        self.week = week
        self.anchor = anchor
        self.first = first
        self.timezone = timezone
        self.hidden = hidden
        self.algorithm = algorithm
    }

    func matches(_ other: Self) -> Bool {
        anchor == other.anchor && timezone == other.timezone && algorithm == other.algorithm &&
            scope == other.scope && hidden == other.hidden
    }

    func selected(date: String, groups: Set<String>, hide: Bool, weekRows: [Row]) throws -> Data? {
        guard var row = days.first(where: { $0["local_date"] as? String == date }) else { return nil }
        let visible = groups.intersection(scope.groups)
        let allCore = visible.isSuperset(of:["activity","sleep","heart","body"])
        let training = visible.isSuperset(of:["activity","heart"])
        let hide = hide || hidden
        let lostVitals = scope.groups.contains("optionalEnhanced") &&
            (!visible.contains("optionalEnhanced") || (scope.groups.contains("body") && !visible.contains("body")))
        if !visible.isSuperset(of:["heart","sleep"]) || lostVitals { row["readiness"] = NSNull() }
        if !allCore || lostVitals { row["trends"] = [] }
        if hide {
            if var sleep = row["sleep"] as? Row {
                sleep["efficiency"] = NSNull()
                sleep["debt_hours"] = NSNull()
                row["sleep"] = sleep
            }
            if var readiness = row["readiness"] as? Row {
                readiness["score"] = NSNull()
                readiness["factors"] = []
                readiness["series"] = []
                row["readiness"] = readiness
            }
            row["trends"] = (row["trends"] as? [Row] ?? []).map { item -> Row in
                var value = item
                value["recent"] = NSNull()
                value["previous"] = NSNull()
                return value
            }
        }
        if hide || !scope.briefs || !allCore || !visible.contains("optionalEnhanced") { row["briefs"] = [] }
        if !visible.contains("sleep") { row["sleep"] = NSNull() }
        if !training { row["workouts"] = [] }
        else if hide {
            row["workouts"] = (row["workouts"] as? [Row] ?? []).map { item -> Row in
                var value = item
                value["load"] = NSNull()
                value["acwr"] = NSNull()
                return value
            }
        }
        func trim(_ raw: Row) -> Row {
            var value = raw
            if !visible.contains("sleep") { value["sleep_nights"] = NSNull() }
            if !visible.contains("activity") {
                value["step_days"] = NSNull()
                value["strength_count"] = NSNull()
            }
            if !training { value["zone_minutes"] = NSNull() }
            return value
        }
        if var totals = row["week"] as? Row {
            if !visible.contains("sleep") { totals["sleep_target_minutes"] = NSNull() }
            if !visible.contains("activity") { totals["steps_target"] = NSNull() }
            for key in ["previous","current"] {
                if let values = totals[key] as? Row { totals[key] = trim(values) }
            }
            row["week"] = totals
        }
        // Calendar math on date-only UTC labels, independent of the phone's DST and locale.
        let format = Date.ISO8601FormatStyle().year().month().day()
        let selected = try format.parse(date)
        var calendar = Calendar(identifier:.iso8601)
        calendar.timeZone = .gmt
        let weekday = (calendar.component(.weekday,from:selected) + 5) % 7
        let start = selected.addingTimeInterval(-Double(7 + weekday) * 86400).formatted(format)
        var result = root
        result["days"] = [row]
        result["week_rows"] = weekRows.filter {
            guard let day = $0["local_date"] as? String else { return false }
            return start <= day && day <= date
        }.map(trim)
        result["hide_scores_mode"] = hide
        return try JSONSerialization.data(withJSONObject:result)
    }
}
