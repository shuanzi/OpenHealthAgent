import Foundation
import HealthKit
import SQLite3
import Darwin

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
    private let root: URL
    private let protectedFileStore: ProtectedFileStore
    private nonisolated let protection: StorageProtectionSignal
    private let syncDirectory: @Sendable (URL) throws -> Void
    private let removeFile: @Sendable (URL) throws -> Void
    private var cleanupPending = true
    private var db: OpaquePointer?
    var isOpen: Bool { db != nil }
    private var file: URL { root.appendingPathComponent("health-state.sqlite") }
    private var staging: URL { root.appendingPathComponent("health-state.sqlite.migrating") }
    private var legacy: URL { root.appendingPathComponent("health-state.json") }

    // Construction is deliberately I/O free, including on MainActor.
    init(root: URL, protectedFileStore: ProtectedFileStore = ProtectedFileStore(),
         stopSignal: SyncPauseState = SyncPauseState(),
         syncDirectory: @escaping @Sendable (URL) throws -> Void = { try ProtectedFileStore.syncDirectory($0) },
         removeFile: @escaping @Sendable (URL) throws -> Void = { try HealthStateStore.unlinkFile($0) }) throws {
        self.root = root
        self.protectedFileStore = protectedFileStore
        protection = StorageProtectionSignal(stopSignal)
        self.syncDirectory = syncDirectory
        self.removeFile = removeFile
    }

    deinit { if let db { Self.closeConnection(db) } }

    nonisolated func useProtectedDataStopSignal(_ signal: SyncPauseState) { protection.use(signal) }

    func prepare() throws {
        try checkAvailable()
        if db != nil {
            if cleanupPending { cleanupPublishedLeftovers() }
            return
        }
        if FileManager.default.fileExists(atPath: file.path) {
            // A published file must never be treated as an uninitialised empty database.
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            guard (attributes[.size] as? NSNumber)?.intValue ?? 0 > 0 else { throw HealthStateStoreError.invalidDatabase }
            try ProtectedFileStore.ensureDirectory(root)
            let opened = try open(file)
            do {
                guard try text(opened, "SELECT value FROM meta WHERE key='schema_version'") == "1",
                      try text(opened, "SELECT value FROM meta WHERE key='migration_complete'") == "1",
                      try text(opened, "PRAGMA quick_check") == "ok" else { throw HealthStateStoreError.invalidDatabase }
                let anchors = try statement(opened, "SELECT type_identifier, anchor_data FROM anchors LIMIT 0")
                sqlite3_finalize(anchors)
                let snapshots = try statement(opened, "SELECT uuid, payload_json FROM snapshots LIMIT 0")
                sqlite3_finalize(snapshots)
                try checkAvailable()
                db = opened
                cleanupPublishedLeftovers()
            } catch {
                Self.closeConnection(opened)
                throw error
            }
        } else if FileManager.default.fileExists(atPath: legacy.path) {
            try publishNewDatabase { database in try self.migrate(into: database) }
        }
        // Missing storage is an empty read-only state; only the first write creates it.
    }

    func close() {
        if let db { Self.closeConnection(db) }
        db = nil
    }

    private static func closeConnection(_ database: OpaquePointer) {
        if sqlite3_get_autocommit(database) == 0 { sqlite3_exec(database, "ROLLBACK", nil, nil, nil) }
        while let statement = sqlite3_next_stmt(database, nil) { sqlite3_finalize(statement) }
        // No outstanding statements remain, so strict close releases descriptors immediately.
        sqlite3_close(database)
    }

    func removeAll() throws {
        close()
        try checkAvailable()
        guard FileManager.default.fileExists(atPath: root.path) else { return }
        try remove(legacy)
        for file in try legacyTemporaryFiles() { try remove(file) }
        try cleanupStaging()
        try syncDirectory(root)
        for name in Self.databaseNames where !name.contains(".migrating") { try remove(root.appendingPathComponent(name)) }
        try syncDirectory(root)
        cleanupPending = false
    }

    func clearAnchors() throws {
        try writeTransaction { database in try self.execute(database, "DELETE FROM anchors") }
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
        try checkAvailable()
        guard !changes.isEmpty else {
            return
        }

        try writeTransaction { database in
            let anchorInsert = try self.statement(database, "INSERT OR REPLACE INTO anchors VALUES (?, ?)")
            defer { sqlite3_finalize(anchorInsert) }
            let anchorDelete = try self.statement(database, "DELETE FROM anchors WHERE type_identifier=?")
            defer { sqlite3_finalize(anchorDelete) }
            let snapshotInsert = try self.statement(database, "INSERT OR REPLACE INTO snapshots VALUES (?, ?)")
            defer { sqlite3_finalize(snapshotInsert) }
            let snapshotDelete = try self.statement(database, "DELETE FROM snapshots WHERE uuid=?")
            defer { sqlite3_finalize(snapshotDelete) }
            let encoder = JSONEncoder()
            for change in changes {
                try self.checkAvailable()
                if let anchor = change.anchor {
                    let data = try NSKeyedArchiver.archivedData(withRootObject: anchor, requiringSecureCoding: true)
                    try self.insert(anchorInsert, key: change.typeIdentifier, data: data)
                } else { try self.delete(anchorDelete, key: change.typeIdentifier) }
                for snapshot in change.snapshots {
                    try self.insert(snapshotInsert, key: snapshot.uuid.uuidString, data: encoder.encode(snapshot))
                }
                for uuid in change.removedUUIDs { try self.delete(snapshotDelete, key: uuid.uuidString) }
            }
        }
    }

    func commit(checkpoint: HealthStateCheckpoint) throws {
        try checkAvailable()
        try commit(changes: checkpoint.stateChanges())
    }

    func anchor(for typeIdentifier: String) throws -> HKQueryAnchor? {
        guard let data = try read("SELECT anchor_data FROM anchors WHERE type_identifier=?", key: typeIdentifier) else { return nil }
        return try NSKeyedUnarchiver.unarchivedObject(
            ofClass: HKQueryAnchor.self,
            from: data
        )
    }

    func snapshot(for uuid: UUID) throws -> HealthObjectSnapshot? {
        guard let data = try read("SELECT payload_json FROM snapshots WHERE uuid=?", key: uuid.uuidString) else { return nil }
        return try Self.legacyDecoder().decode(HealthObjectSnapshot.self, from: data)
    }

    private func checkAvailable() throws {
        guard !protection.isPaused(), !Task.isCancelled else { throw HealthStateStoreError.protectedDataUnavailable }
    }

    private func open(_ url: URL) throws -> OpaquePointer {
        try checkAvailable()
        var opened: OpaquePointer?
        var flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
        #if os(iOS)
        flags |= SQLITE_OPEN_FILEPROTECTION_COMPLETE
        #endif
        let result = sqlite3_open_v2(url.path, &opened, flags, nil)
        guard result == SQLITE_OK, let opened else {
            if let opened { Self.closeConnection(opened) }
            throw HealthStateStoreError.sqlite(result)
        }
        do {
            try execute(opened, "PRAGMA journal_mode=DELETE; PRAGMA synchronous=FULL; PRAGMA temp_store=MEMORY; PRAGMA locking_mode=NORMAL; PRAGMA busy_timeout=2000;")
            let values = try readPragmas(opened)
            guard values["journal_mode"]?.lowercased() == "delete", values["synchronous"] == "2",
                  values["temp_store"] == "2", values["locking_mode"]?.lowercased() == "normal",
                  values["busy_timeout"] == "2000" else { throw HealthStateStoreError.invalidDatabase }
            guard Darwin.chmod(url.path, 0o600) == 0 else { throw Self.posixError() }
            // Always protect before writing schema/data, even with a test injection installed.
            try FileManagerSecurityApplier().applyCompleteProtection(to: url)
            try protectedFileStore.securityApplier.excludeFromBackup(url)
            try ProtectedFileStore.verifySecurity(of: url, permissions: 0o600)
            return opened
        } catch {
            Self.closeConnection(opened)
            throw error
        }
    }

    private func writeTransaction(_ body: (OpaquePointer) throws -> Void) throws {
        try checkAvailable()
        if db == nil && !FileManager.default.fileExists(atPath: file.path) {
            // A first write can migrate and mutate in the same staging transaction.
            // Its injected protection hook still runs exactly once before publication.
            let hasLegacy = FileManager.default.fileExists(atPath: legacy.path)
            try publishNewDatabase { database in
                if hasLegacy { try self.migrate(into: database) }
                try body(database)
            }
            return
        }
        try prepare()
        guard let db else {
            try publishNewDatabase(body)
            return
        }
        try execute(db, "BEGIN IMMEDIATE")
        do {
            try body(db)
            try checkAvailable()
            try protectedFileStore.securityApplier.applyCompleteProtection(to: file)
            try ProtectedFileStore.verifySecurity(of: file, permissions: 0o600)
            try checkAvailable()
            try execute(db, "COMMIT")
        } catch {
            try? execute(db, "ROLLBACK")
            throw error
        }
    }

    private func publishNewDatabase(_ body: (OpaquePointer) throws -> Void) throws {
        try checkAvailable()
        try ProtectedFileStore.ensureDirectory(root)
        try cleanupStaging()
        var stagedDB: OpaquePointer?
        do {
            let database = try open(staging)
            stagedDB = database
            try execute(database, "BEGIN IMMEDIATE; CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY NOT NULL, value TEXT NOT NULL); CREATE TABLE IF NOT EXISTS anchors (type_identifier TEXT PRIMARY KEY NOT NULL, anchor_data BLOB NOT NULL); CREATE TABLE IF NOT EXISTS snapshots (uuid TEXT PRIMARY KEY NOT NULL, payload_json BLOB NOT NULL);")
            try body(database)
            try checkAvailable()
            try execute(database, "INSERT INTO meta VALUES ('schema_version','1'), ('migration_complete','1')")
            try protectedFileStore.securityApplier.applyCompleteProtection(to: staging)
            try ProtectedFileStore.verifySecurity(of: staging, permissions: 0o600)
            try checkAvailable()
            try execute(database, "COMMIT")
            // body has finalised its statements; never publish a live connection.
            let closed = sqlite3_close(database)
            guard closed == SQLITE_OK else { throw HealthStateStoreError.sqlite(closed) }
            stagedDB = nil
            let descriptor = Darwin.open(staging.path, O_RDONLY)
            guard descriptor >= 0 else { throw Self.posixError() }
            let synced = Darwin.fsync(descriptor)
            let syncError = errno
            Darwin.close(descriptor)
            guard synced == 0 else { throw POSIXError(POSIXErrorCode(rawValue: syncError) ?? .EIO) }
            try checkAvailable()
            guard Darwin.rename(staging.path, file.path) == 0 else { throw Self.posixError() }
            try syncDirectory(root)
        } catch {
            if let stagedDB { Self.closeConnection(stagedDB) }
            try? cleanupStaging()
            throw error
        }
        // The old JSON is only disposable after both publication and directory durability.
        cleanupPublishedLeftovers(durabilityConfirmed: true)
        db = try open(file)
    }

    private func migrate(into database: OpaquePointer) throws {
        let anchors = try statement(database, "INSERT OR REPLACE INTO anchors VALUES (?, ?)")
        defer { sqlite3_finalize(anchors) }
        let snapshots = try statement(database, "INSERT OR REPLACE INTO snapshots VALUES (?, ?)")
        defer { sqlite3_finalize(snapshots) }
        let decoder = Self.legacyDecoder()
        let scanner = try LegacyHealthStateScanner(url: legacy, decoder: decoder, checkAvailable: checkAvailable)
        try scanner.scan { section, key, token in
            if section == "anchors" {
                try self.insert(anchors, key: key, data: decoder.decode(Data.self, from: token))
            } else {
                try Self.validateStrictRFC8259JSON(token)
                let snapshot = try decoder.decode(HealthObjectSnapshot.self, from: token)
                guard UUID(uuidString: key) == snapshot.uuid, !snapshot.typeIdentifier.isEmpty else {
                    throw HealthStateStoreError.invalidLegacyJSON
                }
                try self.insert(snapshots, key: snapshot.uuid.uuidString, data: token)
            }
        }
    }

    private static func legacyDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.userInfo[RFC3339Timestamp.legacyStorageDecoding] = true
        return decoder
    }

    // JSONDecoder tolerates some non-JSON numbers and skips unknown values. Validate
    // the complete byte grammar before decoding the snapshot, retaining its raw bytes.
    private static func validateStrictRFC8259JSON(_ data: Data) throws {
        guard String(data: data, encoding: .utf8) != nil else { throw HealthStateStoreError.invalidLegacyJSON }
        try data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            var index = 0
            func consume(_ byte: UInt8) -> Bool {
                guard index < bytes.count, bytes[index] == byte else { return false }
                index += 1
                return true
            }
            func whitespace() {
                while index < bytes.count {
                    switch bytes[index] {
                    case 32, 9, 10, 13: index += 1
                    default: return
                    }
                }
            }
            func digit() -> Bool { index < bytes.count && bytes[index] >= 48 && bytes[index] <= 57 }
            func hexUnit() throws -> Int {
                guard index + 4 <= bytes.count else { throw HealthStateStoreError.invalidLegacyJSON }
                var result = 0
                for _ in 0..<4 {
                    let byte = bytes[index]; index += 1
                    let digit: Int
                    switch byte {
                    case 48...57: digit = Int(byte - 48)
                    case 65...70: digit = Int(byte - 55)
                    case 97...102: digit = Int(byte - 87)
                    default: throw HealthStateStoreError.invalidLegacyJSON
                    }
                    result = result * 16 + digit
                }
                return result
            }
            func string() throws {
                guard consume(34) else { throw HealthStateStoreError.invalidLegacyJSON }
                while index < bytes.count {
                    let byte = bytes[index]; index += 1
                    if byte == 34 { return }
                    guard byte >= 32 else { throw HealthStateStoreError.invalidLegacyJSON }
                    if byte == 92 {
                        guard index < bytes.count else { throw HealthStateStoreError.invalidLegacyJSON }
                        let escape = bytes[index]; index += 1
                        switch escape {
                        case 117:
                            let unit = try hexUnit()
                            if (0xD800...0xDBFF).contains(unit) {
                                guard consume(92), consume(117), (0xDC00...0xDFFF).contains(try hexUnit()) else { throw HealthStateStoreError.invalidLegacyJSON }
                            } else if (0xDC00...0xDFFF).contains(unit) { throw HealthStateStoreError.invalidLegacyJSON }
                        case 34, 92, 47, 98, 102, 110, 114, 116: break
                        default: throw HealthStateStoreError.invalidLegacyJSON
                        }
                    }
                }
                throw HealthStateStoreError.invalidLegacyJSON
            }
            func number() throws {
                _ = consume(45)
                if consume(48) {
                    guard !digit() else { throw HealthStateStoreError.invalidLegacyJSON }
                } else {
                    guard index < bytes.count, bytes[index] >= 49, bytes[index] <= 57 else { throw HealthStateStoreError.invalidLegacyJSON }
                    repeat { index += 1 } while digit()
                }
                if consume(46) {
                    guard digit() else { throw HealthStateStoreError.invalidLegacyJSON }
                    repeat { index += 1 } while digit()
                }
                if consume(101) || consume(69) {
                    if !consume(43) { _ = consume(45) }
                    guard digit() else { throw HealthStateStoreError.invalidLegacyJSON }
                    repeat { index += 1 } while digit()
                }
            }
            func literal(_ text: StaticString) throws {
                let matches = text.withUTF8Buffer { literal in
                    for byte in literal { if !consume(byte) { return false } }
                    return true
                }
                guard matches else { throw HealthStateStoreError.invalidLegacyJSON }
            }
            func value(_ depth: Int) throws {
                guard depth <= 64 else { throw HealthStateStoreError.invalidLegacyJSON }
                whitespace()
                guard index < bytes.count else { throw HealthStateStoreError.invalidLegacyJSON }
                switch bytes[index] {
                case 34: try string()
                case 123:
                    index += 1; whitespace()
                    if consume(125) { return }
                    while true {
                        try string(); whitespace()
                        guard consume(58) else { throw HealthStateStoreError.invalidLegacyJSON }
                        try value(depth + 1); whitespace()
                        if consume(125) { return }
                        guard consume(44) else { throw HealthStateStoreError.invalidLegacyJSON }
                        whitespace()
                    }
                case 91:
                    index += 1; whitespace()
                    if consume(93) { return }
                    while true {
                        try value(depth + 1); whitespace()
                        if consume(93) { return }
                        guard consume(44) else { throw HealthStateStoreError.invalidLegacyJSON }
                    }
                case 116: try literal("true")
                case 102: try literal("false")
                case 110: try literal("null")
                default: try number()
                }
            }
            try value(0); whitespace()
            guard index == bytes.count else { throw HealthStateStoreError.invalidLegacyJSON }
        }
    }

    func pragmaValues() throws -> [String: String] {
        try prepare()
        guard let db else { return [:] }
        return try readPragmas(db)
    }

    private func readPragmas(_ database: OpaquePointer) throws -> [String: String] {
        var values: [String: String] = [:]
        for name in ["journal_mode", "synchronous", "temp_store", "locking_mode", "busy_timeout"] {
            values[name] = try text(database, "PRAGMA \(name)")
        }
        return values
    }
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private func statement(_ database: OpaquePointer, _ sql: String) throws -> OpaquePointer {
        var prepared: OpaquePointer?
        let result = sqlite3_prepare_v2(database, sql, -1, &prepared, nil)
        guard result == SQLITE_OK, let prepared else { throw HealthStateStoreError.sqlite(result) }
        return prepared
    }

    private func execute(_ database: OpaquePointer, _ sql: String) throws {
        let result = sqlite3_exec(database, sql, nil, nil, nil)
        guard result == SQLITE_OK else { throw HealthStateStoreError.sqlite(result) }
    }

    private func text(_ database: OpaquePointer, _ sql: String) throws -> String? {
        let query = try statement(database, sql)
        defer { sqlite3_finalize(query) }
        let result = sqlite3_step(query)
        if result == SQLITE_DONE { return nil }
        guard result == SQLITE_ROW, let value = sqlite3_column_text(query, 0) else { throw HealthStateStoreError.sqlite(result) }
        return String(cString: value)
    }

    private func bindKey(_ query: OpaquePointer, _ key: String) throws {
        let result = key.utf8CString.withUnsafeBufferPointer {
            sqlite3_bind_text(query, 1, $0.baseAddress, Int32($0.count - 1), Self.transient)
        }
        guard result == SQLITE_OK else { throw HealthStateStoreError.sqlite(result) }
    }

    private func insert(_ query: OpaquePointer, key: String, data: Data) throws {
        defer { sqlite3_reset(query); sqlite3_clear_bindings(query) }
        try bindKey(query, key)
        let bound = data.withUnsafeBytes { bytes in
            data.isEmpty ? sqlite3_bind_zeroblob(query, 2, 0)
                : sqlite3_bind_blob(query, 2, bytes.baseAddress, Int32(bytes.count), Self.transient)
        }
        guard bound == SQLITE_OK else { throw HealthStateStoreError.sqlite(bound) }
        let result = sqlite3_step(query)
        guard result == SQLITE_DONE else { throw HealthStateStoreError.sqlite(result) }
    }

    private func delete(_ query: OpaquePointer, key: String) throws {
        defer { sqlite3_reset(query); sqlite3_clear_bindings(query) }
        try bindKey(query, key)
        let result = sqlite3_step(query)
        guard result == SQLITE_DONE else { throw HealthStateStoreError.sqlite(result) }
    }

    private func read(_ sql: String, key: String) throws -> Data? {
        try prepare()
        guard let db else { return nil }
        let query = try statement(db, sql)
        defer { sqlite3_finalize(query) }
        try bindKey(query, key)
        let result = sqlite3_step(query)
        if result == SQLITE_DONE { return nil }
        guard result == SQLITE_ROW else { throw HealthStateStoreError.sqlite(result) }
        let count = Int(sqlite3_column_bytes(query, 0))
        guard let bytes = sqlite3_column_blob(query, 0) else { return Data() }
        return Data(bytes: bytes, count: count)
    }

    private static let databaseNames = ["health-state.sqlite", "health-state.sqlite-journal", "health-state.sqlite-wal", "health-state.sqlite-shm",
        "health-state.sqlite.migrating", "health-state.sqlite.migrating-journal", "health-state.sqlite.migrating-wal", "health-state.sqlite.migrating-shm"]

    private func cleanupStaging() throws {
        for name in Self.databaseNames where name.hasPrefix("health-state.sqlite.migrating") {
            try remove(root.appendingPathComponent(name))
        }
    }

    private func legacyTemporaryFiles() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).filter {
            $0.lastPathComponent.hasPrefix(".health-state.json.") && $0.lastPathComponent.hasSuffix(".tmp")
        }
    }

    private func cleanupPublishedLeftovers(durabilityConfirmed: Bool = false) {
        let candidates = [legacy] + Self.databaseNames.filter { $0.contains(".migrating") }.map { root.appendingPathComponent($0) }
            + ((try? legacyTemporaryFiles()) ?? [])
        let leftovers = candidates.filter { FileManager.default.fileExists(atPath: $0.path) }
        cleanupPending = !leftovers.isEmpty
        guard cleanupPending else { return }
        do { if !durabilityConfirmed { try syncDirectory(root) } }
        catch { return } // Valid SQLite remains authoritative; retain the durable original bytes.
        cleanupPending = false
        for file in leftovers {
            do { try remove(file) } catch { cleanupPending = true }
        }
    }

    private func remove(_ url: URL) throws {
        try removeFile(url)
    }

    nonisolated static func unlinkFile(_ url: URL) throws {
        guard Darwin.unlink(url.path) == 0 || errno == ENOENT else { throw Self.posixError() }
    }

    private static func posixError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}

enum HealthStateStoreError: Error, Equatable {
    case protectedDataUnavailable
    case invalidDatabase
    case invalidLegacyJSON
    case sqlite(Int32)
}

// Allows synchronous lock notifications to reach all actors before queued work resumes.
private final class StorageProtectionSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var signal: SyncPauseState
    init(_ signal: SyncPauseState) { self.signal = signal }
    func use(_ signal: SyncPauseState) { lock.lock(); self.signal = signal; lock.unlock() }
    func isPaused() -> Bool { lock.lock(); defer { lock.unlock() }; return signal.isPaused() }
}

// Only one token is retained at a time. No mapping and no whole-file object graph.
private final class LegacyHealthStateScanner {
    private let descriptor: Int32
    private let buffer: UnsafeMutableBufferPointer<UInt8>
    private var bytes: UnsafeBufferPointer<UInt8> { UnsafeBufferPointer(buffer) }
    private var cursor = 0
    private var count = 0
    private let checkAvailable: () throws -> Void
    private let decoder: JSONDecoder

    init(url: URL, decoder: JSONDecoder, checkAvailable: @escaping () throws -> Void) throws {
        self.checkAvailable = checkAvailable
        self.decoder = decoder
        let opened = Darwin.open(url.path, O_RDONLY)
        guard opened >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        descriptor = opened
        buffer = .allocate(capacity: 256 * 1024)
    }
    deinit { Darwin.close(descriptor); buffer.deallocate() }

    private func peek() throws -> UInt8? {
        if cursor == count {
            try checkAvailable()
            repeat { count = Darwin.read(descriptor, buffer.baseAddress, buffer.count) } while count < 0 && errno == EINTR
            guard count >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            cursor = 0
            if count == 0 { return nil }
        }
        return bytes[cursor]
    }

    private func take() throws -> UInt8 {
        guard let byte = try peek() else { throw HealthStateStoreError.invalidLegacyJSON }
        cursor += 1
        return byte
    }

    private func whitespace() throws {
        while let byte = try peek(), byte == 32 || byte == 9 || byte == 10 || byte == 13 { cursor += 1 }
    }

    private func expect(_ byte: UInt8) throws {
        try whitespace()
        guard try take() == byte else { throw HealthStateStoreError.invalidLegacyJSON }
    }

    private func stringToken() throws -> Data {
        try expect(34)
        var token = Data([34])
        var escaped = false
        while true {
            guard try peek() != nil else { throw HealthStateStoreError.invalidLegacyJSON }
            let start = cursor
            let chunk = bytes
            var position = start
            let end = count
            while position < end {
                let byte = chunk[position]
                position += 1
                if escaped { escaped = false }
                else if byte == 92 { escaped = true }
                else if byte == 34 {
                    cursor = position
                    token.append(chunk.baseAddress! + start, count: position - start)
                    return token
                }
            }
            cursor = position
            token.append(chunk.baseAddress! + start, count: position - start)
        }
    }

    private func objectToken() throws -> Data {
        try expect(123)
        var token = Data([123])
        var depth = 1
        var inString = false
        var escaped = false
        while true {
            guard try peek() != nil else { throw HealthStateStoreError.invalidLegacyJSON }
            let start = cursor
            let chunk = bytes
            var position = start
            let end = count
            while position < end {
                let byte = chunk[position]
                position += 1
                if inString {
                    if escaped { escaped = false }
                    else if byte == 92 { escaped = true }
                    else if byte == 34 { inString = false }
                } else if byte == 34 { inString = true }
                else if byte == 123 { depth += 1 }
                else if byte == 125 {
                    depth -= 1
                    if depth == 0 {
                        cursor = position
                        token.append(chunk.baseAddress! + start, count: position - start)
                        return token
                    }
                }
            }
            cursor = position
            token.append(chunk.baseAddress! + start, count: position - start)
        }
    }

    func scan(_ entry: (String, String, Data) throws -> Void) throws {
        try expect(123)
        var seen: Set<String> = []
        var records = 0
        try whitespace()
        if try peek() != 125 {
            while true {
                let section = try decoder.decode(String.self, from: stringToken())
                guard (section == "anchors" || section == "snapshots"), seen.insert(section).inserted else {
                    throw HealthStateStoreError.invalidLegacyJSON
                }
                try expect(58)
                try expect(123)
                try whitespace()
                if try peek() != 125 {
                    while true {
                        if records % 256 == 0 { try checkAvailable() }
                        try autoreleasepool {
                            let key = try decoder.decode(String.self, from: stringToken())
                            try expect(58)
                            let token = try section == "anchors" ? stringToken() : objectToken()
                            try entry(section, key, token)
                        }
                        records += 1
                        try whitespace()
                        if try peek() == 125 { break }
                        try expect(44)
                    }
                }
                try expect(125)
                try whitespace()
                if try peek() == 125 { break }
                try expect(44)
            }
        }
        try expect(125)
        try whitespace()
        guard seen == ["anchors", "snapshots"], try peek() == nil else { throw HealthStateStoreError.invalidLegacyJSON }
        try checkAvailable()
    }
}
