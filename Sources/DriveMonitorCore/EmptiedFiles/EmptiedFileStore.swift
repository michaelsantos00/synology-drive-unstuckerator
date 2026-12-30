import Foundation

/// One restore, written down before each move so a crash can't leave the file missing or a copy unexplained.
struct EmptiedFileRestore: Codable, Equatable, Sendable {
    enum Phase: String, Codable, Sendable {
        /// Nothing is in the synced folder yet.
        case staging
        /// A copy may be beside the original.
        case published
        /// The original may already have been set aside. Its name must go to the copy, never back to the empty file.
        case placing
        /// The copy has the original's name.
        case placed
    }

    var file: EmptiedFile
    /// The folder Synology Drive syncs. While it's missing, nothing in it can be checked.
    var syncedFolder: String
    var phase = Phase.staging
    /// A folder outside the synced one. It keeps the checked contents until the file is back.
    var workFolder: String
    var copyPath: String?
    var copyInode: UInt64?
    /// The SHA-256 of the contents being restored.
    var digest: String?

    var stagedURL: URL { URL(fileURLWithPath: workFolder).appendingPathComponent("Contents") }
    var setAsideURL: URL { URL(fileURLWithPath: workFolder).appendingPathComponent("Original") }
    var copyURL: URL? { copyPath.map { URL(fileURLWithPath: $0) } }
}

/// Which files were ignored or announced, and the one restore in progress. Separate from the upload repairs' records:
/// an earlier build must still be able to read those.
public final class EmptiedFileStore: @unchecked Sendable {
    struct State: Codable, Equatable {
        var ignored: [EmptiedFile] = []
        /// Files the user was already told about, so each one is announced once.
        var announced: Set<String> = []
        var active: EmptiedFileRestore?
    }

    public let root: URL
    private let lock = NSLock()
    private var saved: State

    /// Fails when the saved state can't be read. A restore it describes might be unfinished, so none may start then.
    public init(root: URL) throws {
        let root = root.standardizedFileURL, misplaced = EmptiedFileError.storage("Restore records must be outside synced folders and symbolic links.")
        guard !root.pathComponents.contains("CloudStorage") else { throw misplaced }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // Links are only resolved in a path that exists.
        guard root.resolvingSymlinksInPath().path == root.path else { throw misplaced }
        self.root = root
        let url = root.appendingPathComponent("State.json")
        do { saved = FileManager.default.fileExists(atPath: url.path) ? try JSONDecoder().decode(State.self, from: Data(contentsOf: url)) : State() }
        catch { throw EmptiedFileError.storage("The restore record at \(url.path) couldn’t be read.") }
    }

    var state: State { lock.withLock { saved } }
    /// Private copies of Synology's records are read here.
    public var readingFolder: URL { root.appendingPathComponent("Reading", isDirectory: true) }
    private var workRoot: URL { root.appendingPathComponent("Work", isDirectory: true) }

    func update(_ change: (inout State) -> Void) throws {
        try lock.withLock {
            var changed = saved
            change(&changed)
            guard changed != saved else { return }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
            let url = root.appendingPathComponent("State.json")
            try DurableFile.write(encoder.encode(changed), to: url)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            saved = changed
        }
    }

    func begin(_ file: EmptiedFile, in syncedFolder: String) throws -> EmptiedFileRestore {
        guard state.active == nil else { throw EmptiedFileError.storage("Another restore hasn’t finished yet.") }
        let folder = workRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let record = EmptiedFileRestore(file: file, syncedFolder: syncedFolder, workFolder: folder.path)
        try update { $0.active = record }
        return record
    }

    func save(_ record: EmptiedFileRestore) throws { try update { $0.active = record } }

    func finish(_ record: EmptiedFileRestore) throws {
        try update { $0.active = nil }
        try? FileManager.default.removeItem(atPath: record.workFolder)
    }

    /// Clears out folders a crash left behind. Only call it when no restore is unfinished.
    func removeLeftovers() {
        guard state.active == nil else { return }
        for folder in [workRoot, readingFolder] { try? FileManager.default.removeItem(at: folder) }
    }
}
