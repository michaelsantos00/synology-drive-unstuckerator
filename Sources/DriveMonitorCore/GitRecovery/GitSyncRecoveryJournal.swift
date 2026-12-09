import Foundation

/// Separate from `RepairOperationStore`: the existing -2005 store treats every JSON file in its
/// directory as a repair journal, so Git records must never share that folder.
public final class GitSyncRecoveryJournal: @unchecked Sendable {
    public let root: URL
    private let lock = NSLock()
    private let settingsURL: URL
    private let recordsURL: URL

    public init(root: URL) throws {
        let root = root.standardizedFileURL
        guard !root.pathComponents.contains("CloudStorage"),
              root.resolvingSymlinksInPath().path == root.path else {
            throw GitSyncRecoveryError.journalUnavailable("Git recovery records must be outside synced folders and symbolic links.")
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        self.root = root
        self.settingsURL = root.appendingPathComponent("Settings.json")
        self.recordsURL = root.appendingPathComponent("Records.json")
    }

    public func loadSettings() throws -> GitSyncRecoverySettings {
        try lock.withLock {
            guard FileManager.default.fileExists(atPath: settingsURL.path) else { return .disabled }
            return try JSONDecoder().decode(GitSyncRecoverySettings.self, from: Data(contentsOf: settingsURL))
        }
    }

    public func saveSettings(_ settings: GitSyncRecoverySettings) throws {
        try lock.withLock {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
            try DurableFile.write(try encoder.encode(settings), to: settingsURL)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: settingsURL.path)
        }
    }

    public func loadRecords() throws -> [GitSyncRecoveryRecord] {
        try lock.withLock {
            guard FileManager.default.fileExists(atPath: recordsURL.path) else { return [] }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode([GitSyncRecoveryRecord].self, from: Data(contentsOf: recordsURL))
        }
    }

    public func saveRecords(_ records: [GitSyncRecoveryRecord]) throws {
        try lock.withLock {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
            encoder.dateEncodingStrategy = .iso8601
            try DurableFile.write(try encoder.encode(records), to: recordsURL)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: recordsURL.path)
        }
    }

    public func load() throws -> (settings: GitSyncRecoverySettings, records: [GitSyncRecoveryRecord]) {
        try (loadSettings(), loadRecords())
    }
}
