import Foundation

enum IngestOperation: String, Codable, Equatable {
    case upsert
    case delete
}

enum IngestSource: String, Codable, Equatable {
    case healthkit
}

enum SleepStage: String, Codable, Equatable {
    case asleep
    case awake
    case inBed = "in_bed"
    case rem
    case core
    case deep
    case unknown
}

enum RFC3339TimestampError: Error, Equatable {
    case invalidFormat(String)
}

struct RFC3339Timestamp: Codable, Equatable {
    let rawValue: String
    // Stored legacy snapshots predate the strict producer-side timestamp contract.
    static let legacyStorageDecoding = CodingUserInfoKey(rawValue: "HealthBridge.legacyStoredTimestamp")!

    init(_ rawValue: String) throws {
        guard Self.isValid(rawValue) else {
            throw RFC3339TimestampError.invalidFormat(rawValue)
        }
        self.rawValue = rawValue
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let value = try container.decode(String.self)
        if decoder.userInfo[Self.legacyStorageDecoding] as? Bool == true {
            guard !value.isEmpty else { throw RFC3339TimestampError.invalidFormat(value) }
            self.init(storedRawValue: value)
        } else { try self.init(value) }
    }

    private init(storedRawValue: String) { rawValue = storedRawValue }

    func encode(to encoder: Encoder) throws {
        guard Self.isValid(rawValue) else {
            throw EncodingError.invalidValue(rawValue, .init(codingPath: encoder.codingPath, debugDescription: "Invalid RFC 3339 timestamp"))
        }
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    func normalizedStrict() throws -> RFC3339Timestamp {
        if Self.isValid(rawValue) { return self }
        var candidate = rawValue
        if candidate.hasSuffix("\n") { candidate.removeLast() }
        var ascii = ""
        for character in candidate {
            if character.unicodeScalars.count == 1,
               character.unicodeScalars.first?.properties.numericType == .decimal,
               let digit = character.wholeNumberValue, (0...9).contains(digit) {
                ascii.append(Character(UnicodeScalar(48 + digit)!))
            } else {
                guard character.isASCII else { throw RFC3339TimestampError.invalidFormat(rawValue) }
                ascii.append(character)
            }
        }
        candidate = ascii
        if candidate.count > 19 {
            let dot = candidate.index(candidate.startIndex, offsetBy: 19)
            if candidate[dot] == "." {
                let start = candidate.index(after: dot)
                var end = start
                while end < candidate.endIndex, candidate[end].isNumber { end = candidate.index(after: end) }
                if candidate.distance(from: start, to: end) > 9 {
                    let excess = candidate.index(start, offsetBy: 9)
                    guard candidate[excess..<end].allSatisfy({ $0 == "0" }) else { throw RFC3339TimestampError.invalidFormat(rawValue) }
                    candidate.removeSubrange(excess..<end)
                }
            }
        }
        do { return try RFC3339Timestamp(candidate) }
        catch { throw RFC3339TimestampError.invalidFormat(rawValue) }
    }

    private static func isValid(_ value: String) -> Bool {
        var bytes = value.utf8.makeIterator()
        func number(_ count: Int) -> Int? {
            var result = 0
            for _ in 0..<count {
                guard let byte = bytes.next(), byte >= 48, byte <= 57 else { return nil }
                result = result * 10 + Int(byte - 48)
            }
            return result
        }
        guard let year = number(4), year > 0, bytes.next() == 45,
              let month = number(2), (1...12).contains(month), bytes.next() == 45,
              let day = number(2), day > 0, bytes.next() == 84,
              let hour = number(2), hour < 24, bytes.next() == 58,
              let minute = number(2), minute < 60, bytes.next() == 58,
              let second = number(2), second < 60 else { return false }
        let days: Int
        switch month {
        case 2: days = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0) ? 29 : 28
        case 4, 6, 9, 11: days = 30
        default: days = 31
        }
        guard day <= days else { return false }
        var suffix = bytes.next()
        if suffix == 46 {
            var digits = 0
            suffix = bytes.next()
            while let byte = suffix, byte >= 48, byte <= 57 {
                digits += 1
                if digits > 9 { return false }
                suffix = bytes.next()
            }
            guard digits > 0 else { return false }
        }
        if suffix == 90 { return bytes.next() == nil }
        guard suffix == 43 || suffix == 45,
              let offsetHour = number(2), offsetHour < 24, bytes.next() == 58,
              let offsetMinute = number(2), offsetMinute < 60 else { return false }
        return bytes.next() == nil
    }
}

enum JSONValue: Codable, Equatable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case object([String: JSONValue])
    case array([JSONValue])
    case null

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([String: JSONValue].self) {
            self = .object(value)
        } else if let value = try? container.decode([JSONValue].self) {
            self = .array(value)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported JSON value"
            )
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case let .string(value): try container.encode(value)
        case let .number(value): try container.encode(value)
        case let .bool(value): try container.encode(value)
        case let .object(value): try container.encode(value)
        case let .array(value): try container.encode(value)
        case .null: try container.encodeNil()
        }
    }
}

struct IngestBatch: Codable, Equatable {
    let deviceID: String
    let batchID: String
    let sentAt: RFC3339Timestamp
    let source: IngestSource
    let samples: [HealthSamplePayload]
    let workouts: [WorkoutPayload]
    let sleepSegments: [SleepSegmentPayload]

    enum CodingKeys: String, CodingKey {
        case deviceID = "device_id"
        case batchID = "batch_id"
        case sentAt = "sent_at"
        case source
        case samples
        case workouts
        case sleepSegments = "sleep_segments"
    }
}

struct HealthSamplePayload: Codable, Equatable {
    let externalUUID: String
    let metricType: String
    let originalType: String
    let operation: IngestOperation
    let value: Double?
    let unit: String?
    let startTime: RFC3339Timestamp
    let endTime: RFC3339Timestamp
    let sourceName: String?
    let sourceDevice: String?
    let metadata: [String: JSONValue]?

    enum CodingKeys: String, CodingKey {
        case externalUUID = "external_uuid"
        case metricType = "metric_type"
        case originalType = "original_type"
        case operation
        case value
        case unit
        case startTime = "start_time"
        case endTime = "end_time"
        case sourceName = "source_name"
        case sourceDevice = "source_device"
        case metadata
    }
}

struct WorkoutPayload: Codable, Equatable {
    let externalUUID: String
    let workoutType: String
    let operation: IngestOperation
    let startTime: RFC3339Timestamp
    let endTime: RFC3339Timestamp
    let durationSec: Int?
    let totalEnergyKcal: Double?
    let distanceM: Double?
    let averageHeartRate: Double?
    let maxHeartRate: Double?
    let sourceName: String?
    let sourceDevice: String?
    let sourceBundleID: String?

    init(
        externalUUID: String,
        workoutType: String,
        operation: IngestOperation,
        startTime: RFC3339Timestamp,
        endTime: RFC3339Timestamp,
        durationSec: Int?,
        totalEnergyKcal: Double?,
        distanceM: Double?,
        averageHeartRate: Double?,
        maxHeartRate: Double?,
        sourceName: String? = nil,
        sourceDevice: String? = nil,
        sourceBundleID: String? = nil
    ) {
        self.externalUUID = externalUUID
        self.workoutType = workoutType
        self.operation = operation
        self.startTime = startTime
        self.endTime = endTime
        self.durationSec = durationSec
        self.totalEnergyKcal = totalEnergyKcal
        self.distanceM = distanceM
        self.averageHeartRate = averageHeartRate
        self.maxHeartRate = maxHeartRate
        self.sourceName = sourceName
        self.sourceDevice = sourceDevice
        self.sourceBundleID = sourceBundleID
    }

    enum CodingKeys: String, CodingKey {
        case externalUUID = "external_uuid"
        case workoutType = "workout_type"
        case operation
        case startTime = "start_time"
        case endTime = "end_time"
        case durationSec = "duration_sec"
        case totalEnergyKcal = "total_energy_kcal"
        case distanceM = "distance_m"
        case averageHeartRate = "avg_heart_rate"
        case maxHeartRate = "max_heart_rate"
        case sourceName = "source_name"
        case sourceDevice = "source_device"
        case sourceBundleID = "source_bundle_id"
    }
}

struct SleepSegmentPayload: Codable, Equatable {
    let externalUUID: String
    let stage: SleepStage
    let operation: IngestOperation
    let startTime: RFC3339Timestamp
    let endTime: RFC3339Timestamp
    let sourceName: String?

    enum CodingKeys: String, CodingKey {
        case externalUUID = "external_uuid"
        case stage
        case operation
        case startTime = "start_time"
        case endTime = "end_time"
        case sourceName = "source_name"
    }
}

struct QuantityRecord: Equatable {
    let uuid: UUID
    let originalType: String
    let value: Double?
    let unit: String?
    let start: RFC3339Timestamp
    let end: RFC3339Timestamp
    let sourceName: String?
    let sourceDevice: String?
    let operation: IngestOperation

    init(
        uuid: UUID,
        originalType: String,
        value: Double?,
        unit: String?,
        start: RFC3339Timestamp,
        end: RFC3339Timestamp,
        sourceName: String?,
        sourceDevice: String?,
        operation: IngestOperation = .upsert
    ) {
        self.uuid = uuid
        self.originalType = originalType
        self.value = value
        self.unit = unit
        self.start = start
        self.end = end
        self.sourceName = sourceName
        self.sourceDevice = sourceDevice
        self.operation = operation
    }
}

struct WorkoutRecord: Equatable {
    let uuid: UUID
    let workoutType: String
    let start: RFC3339Timestamp
    let end: RFC3339Timestamp
    let durationSec: Int?
    let totalEnergyKcal: Double?
    let distanceM: Double?
    let averageHeartRate: Double?
    let maxHeartRate: Double?
    let sourceName: String?
    let sourceDevice: String?
    let sourceBundleID: String?
    let operation: IngestOperation

    init(
        uuid: UUID,
        workoutType: String,
        start: RFC3339Timestamp,
        end: RFC3339Timestamp,
        durationSec: Int?,
        totalEnergyKcal: Double?,
        distanceM: Double?,
        averageHeartRate: Double?,
        maxHeartRate: Double?,
        sourceName: String? = nil,
        sourceDevice: String? = nil,
        sourceBundleID: String? = nil,
        operation: IngestOperation = .upsert
    ) {
        self.uuid = uuid
        self.workoutType = workoutType
        self.start = start
        self.end = end
        self.durationSec = durationSec
        self.totalEnergyKcal = totalEnergyKcal
        self.distanceM = distanceM
        self.averageHeartRate = averageHeartRate
        self.maxHeartRate = maxHeartRate
        self.sourceName = sourceName
        self.sourceDevice = sourceDevice
        self.sourceBundleID = sourceBundleID
        self.operation = operation
    }
}

struct SleepRecord: Equatable {
    let uuid: UUID
    let value: Int
    let start: RFC3339Timestamp
    let end: RFC3339Timestamp
    let sourceName: String?
    let operation: IngestOperation

    init(
        uuid: UUID,
        value: Int,
        start: RFC3339Timestamp,
        end: RFC3339Timestamp,
        sourceName: String?,
        operation: IngestOperation = .upsert
    ) {
        self.uuid = uuid
        self.value = value
        self.start = start
        self.end = end
        self.sourceName = sourceName
        self.operation = operation
    }
}
