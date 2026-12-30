import Darwin
import Foundation
import SQLite3

/// What Synology Drive has on record on this Mac: its sync tasks and, for on-demand folders, the size, date, and
/// content hash of every file. Synology's live databases are never opened. Each read works on a private clone.
public struct SynologyCatalog: Sendable {
    public struct SyncTask: Equatable, Sendable {
        public var id: Int64
        /// The local folder, without a trailing slash.
        public var folder: String
        public var shareName: String
        /// The folder inside the share, `/` for all of it.
        public var remotePath: String
        /// On-demand folders belong to macOS's File Provider. Synology's own sync engine handles the others.
        public var isOnDemand: Bool

        public init(id: Int64, folder: String, shareName: String = "", remotePath: String = "/", isOnDemand: Bool) {
            self.id = id
            self.folder = folder
            self.shareName = shareName
            self.remotePath = remotePath
            self.isOnDemand = isOnDemand
        }

        func contains(_ path: String) -> Bool { path == folder || path.hasPrefix(folder + "/") }
        func relativePath(of path: String) -> String { String(path.dropFirst(folder.count + 1)) }
    }

    public struct Item: Equatable, Sendable {
        public var id: Int64
        public var parent: Int64
        public var name: String
        public var isFile: Bool
        public var size: Int64
        public var modified: Date
        /// Synology's content hash. It depends only on the bytes, so equal hashes mean equal contents.
        public var hash: String

        public init(id: Int64, parent: Int64, name: String, isFile: Bool = true, size: Int64, modified: Date, hash: String) {
            self.id = id
            self.parent = parent
            self.name = name
            self.isFile = isFile
            self.size = size
            self.modified = modified
            self.hash = hash
        }
    }

    private let data: URL
    private let scratch: URL

    /// `scratch` holds the clones while they are read. It must be on the same volume as Synology's data.
    public init(data: URL = SynologyCatalog.defaultDataURL, scratch: URL) {
        self.data = data
        self.scratch = scratch
    }

    public static var defaultDataURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/SynologyDrive/data", isDirectory: true)
    }

    public func tasks() throws -> [SyncTask] {
        try withClone(of: data.appendingPathComponent("db/sys.sqlite")) { database in
            try database.rows("select id, sync_folder, share_name, remote_path, is_mac_on_demand_sync_enable from session_table order by id") { row in
                SyncTask(id: row.integer(0), folder: Self.canonical(row.text(1)), shareName: row.text(2),
                         remotePath: row.text(3), isOnDemand: row.integer(4) != 0)
            }.filter { $0.folder.hasPrefix("/") && $0.folder != "/" }
        }
    }

    /// Reads one on-demand folder's records as they are now. Everything `body` reads comes from the same moment.
    public func withItems<T>(of task: SyncTask, _ body: (Items) throws -> T) throws -> T {
        try withClone(of: data.appendingPathComponent("session/\(task.id)/db/file.db")) { try body(Items(database: $0)) }
    }

    static func canonical(_ path: String) -> String {
        URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.resolvingSymlinksInPath().path
    }

    public final class Items {
        private static let columns = "id, parent, name, type, size, cast(strftime('%s', mtime) as integer), hash"
        private let database: ClonedDatabase
        private var folders: [String: Item] = [:]

        fileprivate init(database: ClonedDatabase) { self.database = database }

        public func item(id: Int64) throws -> Item? {
            try items("id = ?", [.integer(id)]).first
        }

        /// `path` is relative to the task's folder.
        public func item(at path: String) throws -> Item? {
            var current: Item?
            var walked = ""
            for name in path.split(separator: "/").map(String.init) {
                walked += "/" + name
                if let known = folders[walked] { current = known; continue }
                // Names are compared byte for byte there, but one name can be written as composed or decomposed Unicode.
                let spellings = [name, name.precomposedStringWithCanonicalMapping, name.decomposedStringWithCanonicalMapping]
                current = try items("parent = ? and name in (?, ?, ?)", [.integer(current?.id ?? 0)] + spellings.map { .text($0) }).first
                guard let found = current else { return nil }
                if !found.isFile { folders[walked] = found }
            }
            return current
        }

        /// Other files with the same contents, as paths relative to the task's folder.
        public func copies(of item: Item) throws -> [String] {
            guard !item.hash.isEmpty, item.size > 0 else { return [] }
            return try items("size = ? and hash = ? and id <> ?", [.integer(item.size), .text(item.hash), .integer(item.id)])
                .filter(\.isFile).compactMap { try path(of: $0) }
        }

        private func path(of item: Item) throws -> String? {
            var names = [item.name]
            var parent = item.parent
            while parent != 0 {
                guard names.count < 200, let folder = try self.item(id: parent) else { return nil }
                names.append(folder.name)
                parent = folder.parent
            }
            return names.reversed().joined(separator: "/")
        }

        private func items(_ condition: String, _ values: [ClonedDatabase.Value]) throws -> [Item] {
            try database.rows("select \(Self.columns) from items where id <> 0 and \(condition)", values) { row in
                Item(id: row.integer(0), parent: row.integer(1), name: row.text(2), isFile: row.text(3) == "file",
                     size: row.integer(4), modified: Date(timeIntervalSince1970: Double(row.integer(5))), hash: row.text(6))
            }
        }
    }

    // MARK: - Private clones

    private func withClone<T>(of source: URL, _ body: (ClonedDatabase) throws -> T) throws -> T {
        let folder = scratch.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for attempt in 0..<20 {
            if attempt > 0 { usleep(50_000) }
            let clone = folder.appendingPathComponent("\(attempt).db")
            guard try Self.clone(source, to: clone) else { continue }
            return try body(ClonedDatabase(clone))
        }
        throw SynologyCatalogError.busy
    }

    /// Returns false when Synology wrote to the database file meanwhile, so the clone may mix two states.
    /// Additions to the log beside it are harmless: SQLite checks every entry there and ignores an unfinished one.
    private static func clone(_ source: URL, to destination: URL) throws -> Bool {
        let journal = source.path + "-journal"
        guard let before = state(source.path) else {
            throw LocalFileState.isGone(source.path) ? SynologyCatalogError.missing : .unreadable(String(cString: strerror(errno)))
        }
        guard access(journal, F_OK) != 0 else { return false }
        guard clonefile(source.path, destination.path, 0) == 0 else { throw SynologyCatalogError.unreadable(String(cString: strerror(errno))) }
        if clonefile(source.path + "-wal", destination.path + "-wal", 0) != 0, errno != ENOENT {
            throw SynologyCatalogError.unreadable(String(cString: strerror(errno)))
        }
        return state(source.path) == before && access(journal, F_OK) != 0
    }

    private static func state(_ path: String) -> [Int]? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        return [Int(info.st_ino), Int(info.st_size), info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec,
                info.st_ctimespec.tv_sec, info.st_ctimespec.tv_nsec]
    }
}

public enum SynologyCatalogError: Error, LocalizedError, Equatable {
    case missing
    case busy
    case unreadable(String)

    public var errorDescription: String? {
        switch self {
        case .missing: "Synology Drive’s records aren’t on this Mac."
        case .busy: "Synology Drive is updating its records. The app will try again."
        case .unreadable(let reason): "Synology Drive’s records couldn’t be read (\(reason))."
        }
    }
}

/// A clone this app owns. Opening it may finish pending log entries, which is why it must never be the live file.
private final class ClonedDatabase {
    enum Value { case integer(Int64), text(String) }

    struct Row {
        fileprivate let statement: OpaquePointer
        func integer(_ column: Int32) -> Int64 { sqlite3_column_int64(statement, column) }
        func text(_ column: Int32) -> String { sqlite3_column_text(statement, column).map { String(cString: $0) } ?? "" }
    }

    private var handle: OpaquePointer?

    init(_ url: URL) throws {
        guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
            let error = failure()
            sqlite3_close_v2(handle)
            throw error
        }
    }

    deinit { sqlite3_close_v2(handle) }

    func rows<T>(_ sql: String, _ values: [Value] = [], _ make: (Row) -> T) throws -> [T] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw failure() }
        defer { sqlite3_finalize(statement) }
        for (index, value) in values.enumerated() {
            let status = switch value {
            case .integer(let number): sqlite3_bind_int64(statement, Int32(index + 1), number)
            case .text(let text): sqlite3_bind_text(statement, Int32(index + 1), text, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            }
            guard status == SQLITE_OK else { throw failure() }
        }
        var result: [T] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: result.append(make(Row(statement: statement)))
            case SQLITE_DONE: return result
            default: throw failure()
            }
        }
    }

    private func failure() -> SynologyCatalogError {
        .unreadable(handle.map { String(cString: sqlite3_errmsg($0)) } ?? "out of memory")
    }
}
