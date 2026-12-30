import Darwin
import Foundation

/// One restore, written down before each move so a crash can't leave the file missing or another file unexplained.
struct EmptiedFileRestore: Codable, Equatable, Sendable {
    enum Phase: String, Codable, Sendable {
        /// Nothing is in the synced folder yet.
        case staging
        /// A copy may be beside the original.
        case published
        /// The original may already have been set aside. Its name must go to the contents, never back to the empty file.
        case placing
        /// The contents are where `copy` says. What happens to them from now on is the user's.
        case placed
    }

    /// A file this restore put into the synced folder. The inode tells it from any other file under that name.
    struct Copy: Codable, Equatable, Sendable {
        var path: String
        var inode: UInt64

        var url: URL { URL(fileURLWithPath: path) }
        var name: String { url.lastPathComponent }
    }

    var file: EmptiedFile
    /// The folder Synology Drive syncs. While it's missing, nothing in it can be checked.
    var syncedFolder: String
    var phase = Phase.staging
    /// A folder outside the synced one. It keeps the checked contents until the file is back.
    var workFolder: String
    var copy: Copy?
    /// A copy that recovery couldn't use, so it took the work folder's contents instead. It still has to be removed.
    var replacedCopy: Copy?
    /// Where something goes that an app saved to the old file after the swap.
    var savedPath: String?
    /// The SHA-256 of the contents being restored.
    var digest: String?

    var stagedURL: URL { URL(fileURLWithPath: workFolder).appendingPathComponent("Contents") }
    var setAsideURL: URL { URL(fileURLWithPath: workFolder).appendingPathComponent("Original") }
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
    private var saved = State()

    /// Fails when the saved state can't be read. A restore it describes might be unfinished, so none may start then.
    public init(root: URL) throws {
        let root = root.standardizedFileURL, misplaced = EmptiedFileError.storage("Restore records must be outside synced folders and symbolic links.")
        guard !root.pathComponents.contains("CloudStorage") else { throw misplaced }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // Links are only resolved in a path that exists.
        guard root.resolvingSymlinksInPath().path == root.path else { throw misplaced }
        self.root = root
        try reload()
    }

    var state: State { lock.withLock { saved } }
    /// Private copies of Synology's records are read here.
    public var readingFolder: URL { root.appendingPathComponent("Reading", isDirectory: true) }
    private var workRoot: URL { root.appendingPathComponent("Work", isDirectory: true) }
    private var stateURL: URL { root.appendingPathComponent("State.json") }

    /// Reads the saved state again. Another copy of this app may have changed it.
    @discardableResult func reload() throws -> State {
        try lock.withLock {
            saved = try read()
            return saved
        }
    }

    private func read() throws -> State {
        guard FileManager.default.fileExists(atPath: stateURL.path) else { return saved }
        do { return try JSONDecoder().decode(State.self, from: Data(contentsOf: stateURL)) }
        catch { throw EmptiedFileError.storage("The restore record at \(stateURL.path) couldn’t be read.") }
    }

    func update(_ change: (inout State) throws -> Void) throws {
        try lock.withLock {
            // Held until the change is written, so another copy of this app can't write in between.
            let turn = open(root.appendingPathComponent("State.lock").path, O_CREAT | O_RDWR | O_EXLOCK | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard turn >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            defer { close(turn) }
            saved = try read()
            var changed = saved
            try change(&changed)
            guard changed != saved else { return }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
            try DurableFile.write(encoder.encode(changed), to: stateURL)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: stateURL.path)
            saved = changed
        }
    }

    func begin(_ file: EmptiedFile, in syncedFolder: String) throws -> EmptiedFileRestore {
        let folder = workRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let record = EmptiedFileRestore(file: file, syncedFolder: syncedFolder, workFolder: folder.path)
        try update { state in
            guard state.active == nil else { throw EmptiedFileError.storage("Another restore hasn’t finished yet.") }
            state.active = record
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return record
    }

    func save(_ record: EmptiedFileRestore) throws { try update { $0.active = record } }

    /// Forgets a restore that is settled. Until this, a crash can't lose its result, so the user has to know it first.
    func finish(_ record: EmptiedFileRestore) throws {
        try update { if $0.active?.workFolder == record.workFolder { $0.active = nil } }
        try? FileManager.default.removeItem(atPath: record.workFolder)
    }

    /// Clears out folders a crash left behind, unless a restore is unfinished.
    func removeLeftovers() {
        // Inside an update no other copy of this app can begin a restore, which would need its folder.
        try? update { state in
            guard state.active == nil else { return }
            for folder in [workRoot, readingFolder] { try? FileManager.default.removeItem(at: folder) }
        }
    }
}
