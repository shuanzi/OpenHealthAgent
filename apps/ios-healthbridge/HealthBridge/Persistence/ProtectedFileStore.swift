import Foundation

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
    private let securityApplier: any FileSecurityApplying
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
        try FileManagerSecurityApplier().applyCompleteProtection(to: directory)
        try FileManagerSecurityApplier().excludeFromBackup(directory)
    }

    func write(_ data: Data, to file: URL) throws {
        try Self.ensureDirectory(file.deletingLastPathComponent())
        let stagedFile = file.deletingLastPathComponent().appendingPathComponent(
            ".\(file.lastPathComponent).\(UUID().uuidString).tmp"
        )
        defer { try? FileManager.default.removeItem(at: stagedFile) }

        try data.write(to: stagedFile, options: [.atomic, .completeFileProtection])
        try securityApplier.applyCompleteProtection(to: stagedFile)
        try securityApplier.excludeFromBackup(stagedFile)
        try publisher.publish(stagedFile, to: file)
    }
}
