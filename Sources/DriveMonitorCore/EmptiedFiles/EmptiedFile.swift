import Foundation

/// A file with no contents on this Mac, although Synology Drive has contents on record for it.
///
/// For some items macOS records a size of 0 while Synology has the right one. Nothing shows until macOS clears the file to
/// free space and downloads it again: it then keeps 0 bytes. The NAS copy is unaffected.
public struct EmptiedFile: Equatable, Codable, Sendable, Identifiable {
    public var taskID: Int64
    public var itemID: Int64
    public var path: String
    public var inode: UInt64
    /// The size and content hash of the file on the NAS.
    public var size: Int64
    public var hash: String
    public var modified: Date
    /// macOS shows a placeholder and would download an empty file.
    public var isOnlineOnly: Bool

    public var id: String { "\(taskID)-\(itemID)" }
    /// This file with these contents. Ignoring a file or announcing it applies only until its contents change.
    var version: String { "\(id)-\(hash)" }
    public var filename: String { URL(fileURLWithPath: path).lastPathComponent }

    public init(taskID: Int64, itemID: Int64, path: String, inode: UInt64, size: Int64, hash: String, modified: Date, isOnlineOnly: Bool) {
        self.taskID = taskID
        self.itemID = itemID
        self.path = path
        self.inode = inode
        self.size = size
        self.hash = hash
        self.modified = modified
        self.isOnlineOnly = isOnlineOnly
    }

    /// The one rule for calling a file emptied. A file someone emptied on purpose, or one that is still being written,
    /// has a new modification date here that Synology's record does not have yet. An emptied file still has the old one.
    static func match(path: String, task: SynologyCatalog.SyncTask, items: SynologyCatalog.Items) throws -> EmptiedFile? {
        guard task.contains(path), let state = LocalFileState(path), state.isRegular, state.size == 0,
              let item = try items.item(at: task.relativePath(of: path)),
              item.isFile, item.size > 0, !item.hash.isEmpty,
              abs(state.modified.timeIntervalSince(item.modified)) <= 2 else { return nil }
        return EmptiedFile(taskID: task.id, itemID: item.id, path: path, inode: state.inode, size: item.size,
                           hash: item.hash, modified: state.modified, isOnlineOnly: state.isOnlineOnly)
    }
}

/// What a restore is doing now.
public enum EmptiedFileStep: Equatable, Sendable {
    case preparing
    case copying(done: Int64, total: Int64)
    case uploading
    /// The new copy is cleared and downloaded again, to prove it keeps its contents.
    case checking
    case placing
    /// The file is back; macOS still has to pass its name on to Synology Drive.
    case confirming
}

public struct EmptiedFilesSnapshot: Equatable, Sendable {
    /// Confirmed files, without the ignored ones.
    public var files: [EmptiedFile]
    public var ignored: [EmptiedFile]
    public var activeID: String?
    public var step: EmptiedFileStep?
    public var queued: [String]
    /// Why the last attempt for a file stopped.
    public var failures: [String: String]
    /// Set when Synology Drive's records can't be read, so an empty list doesn't mean every file is fine.
    public var problem: String?
    /// Why a restore isn't finished yet. Its file may be missing from its folder until then, and no other restore starts.
    public var unfinished: String?
    public var lastChecked: Date?

    public init(files: [EmptiedFile] = [], ignored: [EmptiedFile] = [], activeID: String? = nil, step: EmptiedFileStep? = nil,
                queued: [String] = [], failures: [String: String] = [:], problem: String? = nil, unfinished: String? = nil, lastChecked: Date? = nil) {
        self.files = files
        self.ignored = ignored
        self.activeID = activeID
        self.step = step
        self.queued = queued
        self.failures = failures
        self.problem = problem
        self.unfinished = unfinished
        self.lastChecked = lastChecked
    }

    public func isRestoring(_ id: String) -> Bool { activeID == id || queued.contains(id) }
}

public enum EmptiedFileError: Error, LocalizedError, Equatable {
    case changed(String)
    case noSource(share: String)
    case wrongSize(found: Int64, expected: Int64)
    case differentContents
    case notEnoughSpace(available: Int64, required: Int64)
    case timedOut(String)
    case notUploaded
    case notKept
    case storage(String)

    public var errorDescription: String? {
        func bytes(_ count: Int64) -> String { ByteCountFormatter.string(fromByteCount: count, countStyle: .file) }
        return switch self {
        case .changed(let reason): reason
        case .noSource(let share):
            "No copy of this file is available to this Mac. Connect to the shared folder “\(share)” in Finder and try again, or choose a copy yourself."
        case .wrongSize(let found, let expected): "That copy is \(bytes(found)), but the file on the NAS is \(bytes(expected)). Nothing was changed."
        case .differentContents: "That copy isn’t the same as the file on the NAS. Nothing was changed."
        case .notEnoughSpace(let available, let required): "Restoring this file needs \(bytes(required)) free. This Mac has \(bytes(available))."
        case .timedOut(let step): "\(step) Nothing was changed. Try again later."
        case .notUploaded: "Synology Drive couldn’t upload a new copy after three tries. Nothing was changed. Try again later."
        case .notKept: "macOS emptied three new copies of this file as well. Nothing was changed, and the file on the NAS is fine."
        case .storage(let reason): reason
        }
    }
}

/// Something a restore leaves beside the file, because removing it could lose someone's work.
enum EmptiedFileNote: Hashable, Sendable {
    case copyLeftBehind(String)
    /// Without a folder when it's one this app can't open.
    case copyMoved(String, folder: String?)
    case nameTaken(String)
    case savedMeanwhile(String)

    func summary(for file: String) -> String {
        switch self {
        case .copyLeftBehind: "A temporary copy is still beside “\(file)”."
        case .copyMoved: "A temporary copy of “\(file)” was moved during its restore."
        case .nameTaken: "“\(file)” was restored under another name."
        case .savedMeanwhile: "An app saved to “\(file)” during its restore."
        }
    }

    var text: String {
        switch self {
        case .copyLeftBehind(let name): "The temporary copy “\(name)” was changed or replaced, is in use, or couldn’t be removed. Check it before you delete it."
        case .copyMoved(let name, let folder?): "The temporary copy is now “\(name)” in the folder “\(folder)”. Check it before you delete it."
        case .copyMoved(let name, nil): "The temporary copy “\(name)” was moved to a folder this app can’t open. Check it before you delete it."
        case .nameTaken(let name): "Another file or a newer version has its name now. The restored contents are beside it, in “\(name)”."
        case .savedMeanwhile(let name): "The restored file has the old contents. What the app saved is beside it, in “\(name)”."
        }
    }
}
