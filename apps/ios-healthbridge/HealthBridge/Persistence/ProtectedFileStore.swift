import Foundation
import Darwin

protocol FileSecurityApplying {
    func applyCompleteProtection(to file: URL) throws
    func excludeFromBackup(_ file: URL) throws
}

struct FileManagerSecurityApplier: FileSecurityApplying {
    func applyCompleteProtection(to file: URL) throws {
        try FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.complete],
            ofItemAtPath: file.path
        )
    }

    func excludeFromBackup(_ file: URL) throws {
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutableFile = file
        try mutableFile.setResourceValues(values)
    }
}

protocol FilePublishing {
    func publish(_ stagedFile: URL, to destination: URL) throws
}

protocol FileReplacing {
    func replaceItem(
        at destination: URL,
        with stagedFile: URL,
        options: FileManager.ItemReplacementOptions
    ) throws
}

struct FileManagerReplacer: FileReplacing {
    func replaceItem(
        at destination: URL,
        with stagedFile: URL,
        options: FileManager.ItemReplacementOptions
    ) throws {
        _ = try FileManager.default.replaceItemAt(
            destination,
            withItemAt: stagedFile,
            options: options
        )
    }
}

struct AtomicFilePublisher: FilePublishing {
    private let replacer: any FileReplacing

    init(replacer: any FileReplacing = FileManagerReplacer()) {
        self.replacer = replacer
    }

    func publish(_ stagedFile: URL, to destination: URL) throws {
        if FileManager.default.fileExists(atPath: destination.path) {
            try replacer.replaceItem(
                at: destination,
                with: stagedFile,
                options: [.usingNewMetadataOnly]
            )
        } else {
            try FileManager.default.moveItem(at: stagedFile, to: destination)
        }
    }
}

struct ProtectedFileStore {
    let securityApplier: any FileSecurityApplying
    private let publisher: any FilePublishing

    init(
        securityApplier: any FileSecurityApplying = FileManagerSecurityApplier(),
        publisher: any FilePublishing = AtomicFilePublisher()
    ) {
        self.securityApplier = securityApplier
        self.publisher = publisher
    }

    static func ensureDirectory(_ directory: URL) throws {
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.complete]
        )
        guard Darwin.chmod(directory.path, 0o700) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        try FileManagerSecurityApplier().applyCompleteProtection(to: directory)
        try FileManagerSecurityApplier().excludeFromBackup(directory)
        try verifySecurity(of: directory, permissions: 0o700)
    }

    static func verifySecurity(of file: URL, permissions: Int) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        let values = try file.resourceValues(forKeys: [.isExcludedFromBackupKey])
        guard (attributes[.posixPermissions] as? NSNumber)?.intValue == permissions,
              values.isExcludedFromBackup == true else { throw POSIXError(.EPERM) }
        #if os(iOS) && !targetEnvironment(simulator)
        guard attributes[.protectionKey] as? FileProtectionType == .complete else { throw POSIXError(.EPERM) }
        #endif
    }

    static func syncDirectory(_ directory: URL) throws {
        let descriptor = Darwin.open(directory.path, O_RDONLY)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { Darwin.close(descriptor) }
        guard Darwin.fsync(descriptor) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    func write(_ data: Data, to file: URL, permissions: Int? = nil) throws {
        try Self.ensureDirectory(file.deletingLastPathComponent())
        let stagedFile = file.deletingLastPathComponent().appendingPathComponent(
            ".\(file.lastPathComponent).\(UUID().uuidString).tmp"
        )
        defer { try? FileManager.default.removeItem(at: stagedFile) }

        try data.write(to: stagedFile, options: [.atomic, .completeFileProtection])
        if let permissions {
            try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: stagedFile.path)
        }
        try securityApplier.applyCompleteProtection(to: stagedFile)
        try securityApplier.excludeFromBackup(stagedFile)
        try publisher.publish(stagedFile, to: file)
    }
}
