import CryptoKit
import Darwin
import Foundation

enum DesktopLocalFile {
    enum Failure: Error { case missing, unsafe }
    static let customSetupDirectoryKey = "oha.mac.customSetupDirectory"
    static let pendingSetupDirectoryKey = "oha.mac.pendingSetupDirectory"

    private struct BootstrapLaunchState: Decodable {
        let launchConfirmed: Bool?
    }

    private struct SetupRedirect: Decodable {
        let targetSetupDir: String
        let readCredentialFiles: [String: String]?
        let adminCredentialFiles: [String: String]?
    }

    static func bootstrapLaunchPending(in directory: URL) throws -> Bool {
        let journal = directory.appendingPathComponent("bootstrap-state.json")
        do {
            return try WireJSON.decode(BootstrapLaunchState.self, from: read(journal, limit: 65_536))
                .launchConfirmed == false
        } catch Failure.missing {
            return false
        }
    }

    static func pendingUpgrade(in directory: URL) throws -> Data? {
        try optionalStateFile(".upgrade-pending.json", in: directory)
    }

    private static func optionalStateFile(_ name: String, in directory: URL) throws -> Data? {
        do {
            return try read(directory.appendingPathComponent(name), limit: 65_536)
        } catch Failure.missing {
            return nil
        }
    }

    private static func routedSetupDirectory(for credential: URL, name: String) throws -> URL {
        var current = credential.deletingLastPathComponent().standardizedFileURL
        var filename = credential.lastPathComponent
        var visited = Set<String>()
        while visited.insert(current.path).inserted {
            // Pending takes precedence while the installer publishes the redirect.
            if try pendingUpgrade(in: current) != nil { return current }
            guard let data = try optionalStateFile(".setup-redirect.json", in: current) else { return current }
            let redirect = try WireJSON.decode(SetupRedirect.self, from: data)
            let files = name == "desktop-admin.json" ? redirect.adminCredentialFiles : redirect.readCredentialFiles
            guard let proof = files?[filename] else { return current }
            let original = try read(current.appendingPathComponent(filename), limit: 65_536)
            let digest = SHA256.hash(data: original).map { String(format: "%02x", $0) }.joined()
            guard digest == proof else { return current }
            guard redirect.targetSetupDir.hasPrefix("/") else { throw Failure.unsafe }
            let target = URL(fileURLWithPath: redirect.targetSetupDir, isDirectory: true).standardizedFileURL
            guard isOwnerDirectory(current), isOwnerDirectory(target) else { throw Failure.unsafe }
            current = target
            filename = name
        }
        throw Failure.unsafe
    }

    private static func isOwnerDirectory(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
            && info.st_uid == geteuid() && info.st_mode & 0o022 == 0
    }

    static func routedCredentialURL(_ url: URL, name: String, readURL: URL? = nil) throws -> URL {
        if let readURL {
            let primary = readURL.deletingLastPathComponent()
            let routed = try routedSetupDirectory(for: readURL, name: "desktop-read.json")
            guard try pendingUpgrade(in: routed) == nil else { throw Failure.missing }
            if routed.path != primary.standardizedFileURL.path {
                return routed.appendingPathComponent(name)
            }
            return url
        }
        let directory = url.deletingLastPathComponent()
        let routed = try routedSetupDirectory(for: url, name: name)
        return routed.path == directory.standardizedFileURL.path ? url : routed.appendingPathComponent(name)
    }

    static func readCredential(_ url: URL) throws -> Data {
        let directory = url.deletingLastPathComponent()
        if try pendingUpgrade(in: directory) != nil {
            throw Failure.missing
        }
        if ["desktop-read.json", "desktop-admin.json"].contains(url.lastPathComponent),
           try bootstrapLaunchPending(in: directory) {
            throw Failure.missing
        }
        return try read(url, limit: 65_536)
    }

    static func defaultSetupDirectory(home: URL) -> URL {
        home.appendingPathComponent("OpenHealthAgentPersonal/setup", isDirectory: true)
    }

    static func setupDirectory(defaults: UserDefaults, key: String = customSetupDirectoryKey) -> URL? {
        guard let path = defaults.string(forKey: key), path.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    static func preferredSetupDirectory(home: URL, defaults: UserDefaults, selection: URL?) -> URL {
        selection ?? setupDirectory(defaults: defaults) ?? defaultSetupDirectory(home: home)
    }

    static func configurationURL(_ filename: String, environmentKey: String,
                                 environment: [String: String], home: URL,
                                 defaults: UserDefaults, setupDirectory: URL?) -> URL {
        if let path = environment[environmentKey], !path.isEmpty {
            return URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        }
        return preferredSetupDirectory(home: home, defaults: defaults, selection: setupDirectory).appendingPathComponent(filename)
    }

    static func read(_ url: URL, limit: Int) throws -> Data {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            throw errno == ENOENT ? Failure.missing : Failure.unsafe
        }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_mode & 0o7777 == 0o600,
              info.st_nlink == 1, info.st_size <= limit,
              let data = try file.read(upToCount: limit + 1), data.count <= limit
        else { throw Failure.unsafe }
        return data
    }
}
