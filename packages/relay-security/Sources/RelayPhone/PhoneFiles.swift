import Darwin
import Foundation

/// The staging inode is protected and excluded from backup before any record bytes are written.
struct PhoneFiles {
    struct Hooks: Sendable {
        var beforeWriting: (@Sendable (URL) throws -> Void)?
        var beforePublishing: (@Sendable (URL, URL) throws -> Void)?
        var beforeRemoving: (@Sendable (URL) throws -> Void)?
        #if DEBUG && targetEnvironment(simulator)
        // Simulator lacks a device Data Protection class. Opt in only in tests
        // of file lifecycle that do not assert protection attributes.
        var simulateCompleteProtection = false
        #endif
    }

    let root: URL
    var hooks = Hooks()
    private let fm = FileManager.default
    private static let stagingPrefix = ".relay-stage-"

    func names() throws -> [String] {
        do {
            try requireDirectory()
            return try fm.contentsOfDirectory(atPath: root.path)
        } catch where Self.isMissing(error) {
            return []
        } catch {
            throw PhoneOutboxError.storageUnavailable
        }
    }

    func discardInterruptedWrites() throws {
        for name in try names() where Self.isStage(name) {
            try remove(name)
        }
    }

    // Queue scans only need type and byte count. lstat checks the entry itself, including links.
    private func metadata(_ url: URL) throws -> stat {
        var info = stat()
        guard Darwin.lstat(url.path, &info) == 0 else {
            if errno == ENOENT { throw CocoaError(.fileReadNoSuchFile) }
            throw PhoneOutboxError.storageUnavailable
        }
        return info
    }

    private func regularFileSize(_ url: URL) throws -> Int {
        let info = try metadata(url)
        guard info.st_mode & S_IFMT == S_IFREG, let size = Int(exactly: info.st_size), size >= 0 else {
            throw PhoneOutboxError.storageUnavailable
        }
        return size
    }

    func size(of name: String) throws -> Int {
        do { return try regularFileSize(root.appendingPathComponent(name)) }
        catch { throw PhoneOutboxError.storageUnavailable }
    }

    func read(_ name: String, limit: Int) throws -> Data? {
        let url = root.appendingPathComponent(name)
        do {
            try requireDirectory()
            let size = try regularFileSize(url)
            guard (1...limit).contains(size) else { throw PhoneOutboxError.storageUnavailable }
            let data = try Data(contentsOf: url)
            guard data.count == size else { throw PhoneOutboxError.storageUnavailable }
            return data
        } catch where Self.isMissing(error) {
            return nil
        } catch {
            throw PhoneOutboxError.storageUnavailable
        }
    }

    func write(_ bytes: Data, to name: String) throws {
        let stage = root.appendingPathComponent(Self.stagingPrefix + UUID().uuidString.lowercased())
        let destination = root.appendingPathComponent(name)
        do {
            try prepareRoot()
            defer { try? fm.removeItem(at: stage) }
            var attributes: [FileAttributeKey: Any] = [.posixPermissions: 0o600]
            #if os(iOS)
            attributes[.protectionKey] = FileProtectionType.complete
            #endif
            guard fm.createFile(atPath: stage.path, contents: nil, attributes: attributes) else {
                throw PhoneOutboxError.storageUnavailable
            }
            try protect(stage)
            try hooks.beforeWriting?(stage)
            let handle = try FileHandle(forWritingTo: stage)
            do {
                try handle.write(contentsOf: bytes)
                try handle.synchronize()
                try handle.close()
            } catch {
                try? handle.close()
                throw error
            }
            try hooks.beforePublishing?(stage, destination)
            guard Darwin.rename(stage.path, destination.path) == 0 else {
                throw PhoneOutboxError.storageUnavailable
            }
            try syncDirectory(root)
        } catch {
            throw PhoneOutboxError.storageUnavailable
        }
    }

    func remove(_ name: String) throws {
        do {
            try requireDirectory()
            let file = root.appendingPathComponent(name)
            try hooks.beforeRemoving?(file)
            try fm.removeItem(at: file)
            try syncDirectory(root)
        } catch where Self.isMissing(error) {
            return
        } catch {
            throw PhoneOutboxError.storageUnavailable
        }
    }

    static func isStage(_ name: String) -> Bool {
        name.hasPrefix(stagingPrefix) && UUID(uuidString: String(name.dropFirst(stagingPrefix.count))) != nil
    }

    private func prepareRoot() throws {
        let attrs: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        guard root.isFileURL else { throw PhoneOutboxError.storageUnavailable }
        try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: attrs)
        try requireDirectory()
        try protect(root)
        // Persist the directory entry as well as its future record entries.
        try syncDirectory(root.deletingLastPathComponent())
    }

    private func requireDirectory() throws {
        guard root.isFileURL, try metadata(root).st_mode & S_IFMT == S_IFDIR else {
            throw PhoneOutboxError.storageUnavailable
        }
    }

    private func protect(_ url: URL) throws {
        #if os(iOS)
        try fm.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
        let attrs = try fm.attributesOfItem(atPath: url.path)
        #if DEBUG && targetEnvironment(simulator)
        let verified = attrs[.protectionKey] as? FileProtectionType == .complete || hooks.simulateCompleteProtection
        #else
        let verified = attrs[.protectionKey] as? FileProtectionType == .complete
        #endif
        guard verified else {
            throw PhoneOutboxError.storageUnavailable
        }
        #endif
        var target = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try target.setResourceValues(values)
        guard try target.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true else {
            throw PhoneOutboxError.storageUnavailable
        }
    }

    private func syncDirectory(_ directory: URL) throws {
        let fd = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY)
        guard fd >= 0 else { throw PhoneOutboxError.storageUnavailable }
        defer { Darwin.close(fd) }
        guard Darwin.fsync(fd) == 0 else { throw PhoneOutboxError.storageUnavailable }
    }

    private static func isMissing(_ error: Error) -> Bool {
        let nsError = error as NSError
        return nsError.domain == NSCocoaErrorDomain
            && [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(nsError.code)
    }
}
