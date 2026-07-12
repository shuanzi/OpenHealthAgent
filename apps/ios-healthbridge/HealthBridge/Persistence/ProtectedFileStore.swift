import Foundation

protocol FileProtectionApplying {
    func apply(_ protection: FileProtectionType, to file: URL) throws
}

struct FileManagerProtectionApplier: FileProtectionApplying {
    func apply(_ protection: FileProtectionType, to file: URL) throws {
        try FileManager.default.setAttributes(
            [.protectionKey: protection],
            ofItemAtPath: file.path
        )
    }
}

struct ProtectedFileStore {
    private let protectionApplier: any FileProtectionApplying

    init(protectionApplier: any FileProtectionApplying = FileManagerProtectionApplier()) {
        self.protectionApplier = protectionApplier
    }

    static func ensureDirectory(_ directory: URL) throws {
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
    }

    func write(_ data: Data, to file: URL) throws {
        try Self.ensureDirectory(file.deletingLastPathComponent())
        try data.write(to: file, options: .atomic)
        try protectionApplier.apply(.complete, to: file)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutableFile = file
        try mutableFile.setResourceValues(values)
    }
}
