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

    init(_ rawValue: String) throws {
        guard Self.isValid(rawValue) else {
            throw RFC3339TimestampError.invalidFormat(rawValue)
        }
        self.rawValue = rawValue
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        try self.init(container.decode(String.self))
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    private static func isValid(_ value: String) -> Bool {
        let pattern = #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2})$"#
        guard value.range(of: pattern, options: .regularExpression) != nil else {
            return false
        }

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = value.contains(".")
            ? [.withInternetDateTime, .withFractionalSeconds]
            : [.withInternetDateTime]
        return formatter.date(from: value) != nil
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
