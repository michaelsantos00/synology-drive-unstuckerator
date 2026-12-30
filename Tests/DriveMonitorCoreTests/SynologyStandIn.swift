import CryptoKit
import Darwin
import Foundation
import SQLite3
import Synchronization
@testable import DriveMonitorCore

/// Stands in for Synology Drive and macOS's File Provider: SQLite files laid out like Synology's, and a provider that
/// follows files by inode the way macOS does. A file macOS recorded with the wrong size comes back empty from a download.
final class SynologyStandIn: @unchecked Sendable {
    struct Provided {
        var id: Int64
        var isUploaded = false
        /// What macOS has on record. 0 for a file with contents is the fault this feature repairs.
        var recordedSize: Int64 = 0
        var contents = Data()
        var isOnlineOnly = false
        var checksLeft = 0
    }

    let root: URL
    let folder: URL
    let share: URL
    let support: URL
    let data: URL
    let task: SynologyCatalog.SyncTask
    private let lock = NSRecursiveLock()
    private let database: OpaquePointer
    private var provided: [UInt64: Provided] = [:]
    private var folders: [String: Int64] = ["": 0]
    private var nextID: Int64 = 100
    private var openForWriting: Set<UInt64> = []
    private var isRemoved = false

    // What a test can change.
    var clock = Date(timeIntervalSince1970: 1_798_000_000)
    var freeSpace: Int64 = 1 << 40
    var mounted: [String]
    var checksUntilUploaded = 1
    /// How many of the next new files macOS records with a size of 0.
    var badRecords = 0
    /// The next new files fail to upload with this error.
    var uploadFailures = 0
    var refusesToClear = false
    /// False while Synology Drive doesn't send any file back.
    var answersDownloads = true
    /// While uploads are held, checks of new files get no answer, so a restore can't give up before the test has acted.
    private var isHoldingUploads = false
    /// False while Synology Drive hears nothing about changes to the folder.
    var isPassingChangesOn = true
    /// Runs before each status check, so a test can change something mid-restore.
    var beforeCheck: (@Sendable (SynologyStandIn, String) throws -> Void)?
    /// Runs when the restore asks whether an app is writing to the file, the last question before the swap.
    var beforeSwap: (@Sendable (SynologyStandIn) throws -> Void)?
    /// Runs when anything else is about to be deleted and it asks the same about that: a copy, or the old file.
    var beforeDeletion: (@Sendable (SynologyStandIn, URL) throws -> Void)?
    /// How long macOS takes to say whether an app has a file open for writing.
    var answerTime: Duration = .zero
    /// Runs in each pause of a restore.
    var duringPause: (@Sendable (SynologyStandIn) -> Void)?
    private(set) var cleared: [String] = []
    private(set) var paused: Duration = .zero
    private var answering: Duration = .zero
    /// Nothing really waits here, so this is the time a restore would have taken so far.
    var uptime: Duration { lock.withLock { paused + answering } }

    init(remotePath: String = "/") throws {
        root = URL(fileURLWithPath: FileManager.default.temporaryDirectory.path).resolvingSymlinksInPath()
            .appendingPathComponent("synology-\(UUID().uuidString)", isDirectory: true)
        folder = root.appendingPathComponent("Drive")
        share = root.appendingPathComponent("Share")
        support = root.appendingPathComponent("Support")
        data = root.appendingPathComponent("Synology")
        mounted = [share.path]
        for url in [folder, share.appendingPathComponent(remotePath), support, data.appendingPathComponent("db"),
                    data.appendingPathComponent("session/22/db")] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        task = SynologyCatalog.SyncTask(id: 22, folder: folder.path, shareName: "Work", remotePath: remotePath, isOnDemand: true)
        var handle: OpaquePointer?
        guard sqlite3_open(data.appendingPathComponent("session/22/db/file.db").path, &handle) == SQLITE_OK, let handle else { throw CocoaError(.fileWriteUnknown) }
        database = handle
        run("pragma journal_mode = wal")
        run("""
            create table items (id integer primary key not null, parent integer not null, sync_id integer not null default 0,
              type text not null, name text not null collate binary, size integer not null default 0,
              hash text not null default '', mtime text not null default '1970-01-01T00:00:00.000')
            """)
        run("create index index_items_on_parent_name on items (parent, name)")
        run("insert into items (id, parent, type, name) values (0, 0, 'folder', '')")
        try saveTasks([task])
    }

    deinit { sqlite3_close(database) }

    /// After a failed test a restore can still be running. Without its files it gets errors, but they mustn't end the other tests too.
    func remove() {
        lock.withLock { isRemoved = true }
        try? FileManager.default.removeItem(at: root)
    }

    /// New files don't finish uploading until `releaseUploads`. One that was already waiting never does.
    func holdUploads() { lock.withLock { (checksUntilUploaded, isHoldingUploads) = (.max, true) } }
    func releaseUploads() { lock.withLock { (checksUntilUploaded, isHoldingUploads) = (1, false) } }

    var catalog: SynologyCatalog { SynologyCatalog(data: data, scratch: support.appendingPathComponent("Reading")) }

    /// Synology's task list uses the older rollback journal, unlike its file records.
    func saveTasks(_ tasks: [SynologyCatalog.SyncTask]) throws {
        let url = data.appendingPathComponent("db/sys.sqlite")
        try? FileManager.default.removeItem(at: url)
        var handle: OpaquePointer?
        guard sqlite3_open(url.path, &handle) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
        defer { sqlite3_close(handle) }
        sqlite3_exec(handle, "create table session_table (id integer primary key, share_name text, remote_path text, sync_folder text, is_mac_on_demand_sync_enable integer)", nil, nil, nil)
        for task in tasks {
            sqlite3_exec(handle, "insert into session_table values (\(task.id), '\(task.shareName)', '\(task.remotePath)', '\(task.folder)/', \(task.isOnDemand ? 1 : 0))", nil, nil, nil)
        }
    }

    // MARK: - Files

    /// A file that synced normally: here, at Synology, and on the share.
    @discardableResult
    func addFile(_ path: String, _ contents: String, modified: Date? = nil) throws -> URL {
        try lock.withLock {
            let url = folder.appendingPathComponent(path)
            for file in [url, shared(path)] {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(contents.utf8).write(to: file)
                try FileManager.default.setAttributes([.modificationDate: modified ?? clock.addingTimeInterval(-86_400)], ofItemAtPath: file.path)
            }
            provided[inode(url)] = Provided(id: newID(), isUploaded: true, recordedSize: Int64(contents.utf8.count), contents: Data(contents.utf8))
            try publish()
            return url
        }
    }

    /// What macOS leaves behind when it downloads a file again with a size of 0 on record.
    @discardableResult
    func addEmptiedFile(_ path: String, _ contents: String) throws -> URL {
        let url = try addFile(path, contents)
        try empty(url)
        lock.withLock { provided[inode(url)]?.recordedSize = 0 }
        return url
    }

    /// Someone saved a new version on the NAS, and this Mac doesn't have it yet.
    func changeOnNAS(_ path: String, _ contents: String) throws {
        try lock.withLock {
            provided[inode(folder.appendingPathComponent(path))]?.contents = Data(contents.utf8)
            try publish()
        }
    }

    /// Changes what Synology Drive has on record for a file, also when the file isn't in the folder. Nil: it was deleted on the NAS.
    func changeRecord(_ path: String, _ values: String?) throws {
        guard let id = try record(path)?.id else { throw CocoaError(.fileNoSuchFile) }
        lock.withLock { run(values.map { "update items set \($0) where id = \(id)" } ?? "delete from items where id = \(id)") }
    }

    /// Empties a file without touching its modification date.
    func empty(_ url: URL) throws {
        let modified = try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
        guard truncate(url.path, 0) == 0 else { throw POSIXError(.EIO) }
        try FileManager.default.setAttributes([.modificationDate: modified ?? clock], ofItemAtPath: url.path)
    }

    func shared(_ path: String) -> URL { share.appendingPathComponent(task.remotePath).appendingPathComponent(path) }

    func emptied(_ path: String) throws -> EmptiedFile? {
        try catalog.withItems(of: task) { try EmptiedFile.match(path: folder.appendingPathComponent(path).path, task: task, items: $0) }
    }

    func record(_ path: String) throws -> SynologyCatalog.Item? {
        try catalog.withItems(of: task) { try $0.item(at: path) }
    }

    /// Whether the file would keep its contents if macOS cleared it and downloaded it again.
    func survivesClearing(_ url: URL) -> Bool {
        lock.withLock { provided[inode(url)].map { $0.recordedSize == Int64($0.contents.count) } ?? false }
    }

    var names: [String] {
        (FileManager.default.enumerator(atPath: folder.path)?.allObjects as? [String] ?? []).sorted()
    }

    static func hash(_ data: Data) -> String { SHA256.hash(data: data).prefix(16).map { String(format: "%02x", $0) }.joined() }

    /// An app opens a file to write to it. Moving the file doesn't change that.
    func openInAnApp(_ url: URL) { lock.withLock { _ = openForWriting.insert(inode(url)) } }
    func closeInAllApps() { lock.withLock { openForWriting = [] } }
    func isOpenInAnApp(_ url: URL) -> Bool { lock.withLock { openForWriting.contains(inode(url)) } }

    // MARK: - macOS

    var system: EmptiedFileSystem {
        EmptiedFileSystem(
            evaluate: { [self] path in
                let answer = try evaluate(path)
                while path.contains(".__requeued-"), lock.withLock({ isHoldingUploads }) { try await Task.sleep(for: .milliseconds(5)) }
                return answer
            },
            isOpenForWriting: { [self] path in
                // The real check waits its turn when others are running, and canceling ends that.
                try Task.checkCancellation()
                let url = URL(fileURLWithPath: path)
                lock.withLock { answering += answerTime }
                if path.hasPrefix(folder.path + "/"), !path.contains(".__requeued-") { try beforeSwap?(self) } else { try beforeDeletion?(self, url) }
                guard FileManager.default.fileExists(atPath: path) else { throw MonitoringError.blocked(reason: "The open-file check reported an error.") }
                return isOpenInAnApp(url)
            },
            isOnlineOnly: { [self] url in lock.withLock { provided[inode(url)]?.isOnlineOnly ?? false } },
            clear: { [self] url in
                try lock.withLock {
                    guard !refusesToClear, var file = provided[inode(url)], file.isUploaded else { throw CocoaError(.fileNoSuchFile) }
                    file.isOnlineOnly = true
                    provided[inode(url)] = file
                    cleared.append(url.lastPathComponent)
                    // macOS still shows the full size. Reading without a download would find zeros here.
                    try rewrite(url, Data(count: file.contents.count))
                }
            },
            download: { [self] url in
                try lock.withLock {
                    guard answersDownloads, var file = provided[inode(url)], file.isOnlineOnly else { return }
                    file.isOnlineOnly = false
                    provided[inode(url)] = file
                    try rewrite(url, file.recordedSize == Int64(file.contents.count) ? file.contents : Data())
                }
            },
            freeSpace: { [self] _ in lock.withLock { freeSpace } },
            mountedFolders: { [self] share in lock.withLock { share == task.shareName ? mounted : [] } },
            pause: { [self] duration in
                try Task.checkCancellation()
                lock.withLock {
                    paused += duration
                    clock += Double(duration.components.seconds)
                }
                duringPause?(self)
                await Task.yield()
            },
            now: { [self] in lock.withLock { clock } },
            uptime: { [self] in uptime })
    }

    private func evaluate(_ path: String) throws -> EvaluationParseResult {
        try beforeCheck?(self, path)
        return try lock.withLock {
            let url = URL(fileURLWithPath: path)
            guard FileManager.default.fileExists(atPath: path) else { return .missingItem }
            let key = inode(url)
            var file = try provided[key] ?? adopt(url)
            provided[key] = file
            if !file.isUploaded {
                if uploadFailures > 0 {
                    uploadFailures -= 1
                    return .item(FileProviderItemState(isUploaded: false, itemIdentifier: "\(file.id)",
                                                       uploadingErrorDomain: "NSFileProviderErrorDomain", uploadingErrorCode: -2005, uploadingErrorRaw: "-2005"))
                }
                file.checksLeft -= 1
                file.isUploaded = file.checksLeft < 0
                provided[key] = file
            }
            try publish()
            return .item(FileProviderItemState(isExcludedFromSync: false, isSyncPaused: false, isUploaded: file.isUploaded,
                                               isUploading: !file.isUploaded, itemIdentifier: "\(file.id)"))
        }
    }

    private func adopt(_ url: URL) throws -> Provided {
        let contents = try Data(contentsOf: url)
        let isBad = badRecords > 0
        if isBad { badRecords -= 1 }
        return Provided(id: newID(), recordedSize: isBad ? 0 : Int64(contents.count), contents: contents, checksLeft: checksUntilUploaded)
    }

    /// Passes the folder's current state on to Synology: new files, new names, and removals.
    private func publish() throws {
        guard isPassingChangesOn else { return }
        run("begin")
        run("delete from items where type = 'file'")
        for path in names {
            let url = folder.appendingPathComponent(path)
            var info = stat()
            guard lstat(url.path, &info) == 0 else { continue }
            let parent = folders[(path as NSString).deletingLastPathComponent] ?? 0
            if info.st_mode & S_IFMT == S_IFDIR {
                if folders[path] == nil {
                    folders[path] = newID()
                    run("insert into items (id, parent, type, name) values (\(folders[path]!), \(parent), 'folder', '\((path as NSString).lastPathComponent)')")
                }
            } else if let file = provided[UInt64(info.st_ino)], file.isUploaded {
                let seconds = info.st_mtimespec.tv_sec
                run("""
                    insert into items (id, parent, type, name, size, hash, mtime) values (\(file.id), \(parent), 'file', '\((path as NSString).lastPathComponent)',
                      \(file.contents.count), '\(Self.hash(file.contents))', strftime('%Y-%m-%dT%H:%M:%S.000', \(seconds), 'unixepoch'))
                    """)
            }
        }
        run("commit")
    }

    /// Replaces the bytes in place, keeping the inode, mode, and modification date.
    private func rewrite(_ url: URL, _ contents: Data) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        chmod(url.path, 0o600)
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: contents)
        try handle.close()
        try FileManager.default.setAttributes([.modificationDate: attributes[.modificationDate]!, .posixPermissions: attributes[.posixPermissions]!],
                                              ofItemAtPath: url.path)
    }

    private func inode(_ url: URL) -> UInt64 {
        var info = stat()
        return lstat(url.path, &info) == 0 ? UInt64(info.st_ino) : 0
    }

    private func newID() -> Int64 { nextID += 1; return nextID }

    private func run(_ sql: String) {
        var message: UnsafeMutablePointer<CChar>?
        let status = sqlite3_exec(database, sql, nil, nil, &message)
        precondition(status == SQLITE_OK || isRemoved, message.map { String(cString: $0) } ?? "SQLite error")
    }
}
