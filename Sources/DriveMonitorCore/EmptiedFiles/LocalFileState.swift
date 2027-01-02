import Darwin
import Foundation

/// A file's metadata, read without downloading it.
struct LocalFileState: Equatable, Sendable {
    var inode: UInt64
    var size: Int64
    var modified: Date
    var isRegular: Bool
    var isOnlineOnly: Bool

    init?(_ path: String) {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        inode = UInt64(info.st_ino)
        size = info.st_size
        modified = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9)
        isRegular = (info.st_mode & S_IFMT) == S_IFREG
        isOnlineOnly = info.st_flags & UInt32(SF_DATALESS) != 0
    }

    /// Whether nothing is at `path`. False when that can't be told, for example without permission for its folder.
    static func isGone(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) != 0 && (errno == ENOENT || errno == ENOTDIR)
    }

    enum Place: Equatable, Sendable {
        case path(String)
        /// It exists, but in a folder this app has no permission for. macOS doesn't say which.
        case hidden
        /// Deleted, in the Trash, or on another volume.
        case gone
    }

    /// Where the file with this inode is now, looking on the volume of `folder`. Throws when that folder is missing.
    static func place(ofInode inode: UInt64, onVolumeOf folder: String) throws -> Place {
        var volume = statfs()
        guard statfs(folder, &volume) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return withUnsafeTemporaryAllocation(of: CChar.self, capacity: Int(MAXPATHLEN)) { buffer in
            guard fsgetpath(buffer.baseAddress!, buffer.count, &volume.f_fsid, inode) > 0 else { return errno == ENOENT ? .gone : .hidden }
            let path = String(cString: buffer.baseAddress!)
            // On other volumes than the home folder's, the Trash is called .Trashes.
            return path.contains("/.Trash") ? .gone : .path(path)
        }
    }
}

enum EmptyFileSearch {
    /// Every regular file of 0 bytes in `folder`, and the folders inside it that couldn't be read.
    static func files(in folder: String) throws -> (empty: [String], unread: Set<String>) {
        var empty: [String] = []
        let unread = try FolderTree.files(in: folder) { entry in
            guard entry.pointee.fts_statp.pointee.st_size == 0 else { return }
            let path = String(cString: entry.pointee.fts_path)
            if !path.contains(".__requeued-") { empty.append(path) }
        }
        return (empty, unread)
    }
}

enum OnlineOnlySearch {
    /// The folders in `folder`, itself included, that directly contain an online-only file of at least `size` bytes.
    static func folders(in folder: String, withFilesOf size: Int64) throws -> Set<String> {
        var found: Set<String> = []
        try FolderTree.files(in: folder) { entry in
            let file = entry.pointee.fts_statp.pointee
            guard file.st_size >= size, file.st_flags & UInt32(SF_DATALESS) != 0 else { return }
            found.insert((String(cString: entry.pointee.fts_path) as NSString).deletingLastPathComponent)
        }
        return found
    }
}

enum FolderTree {
    /// Goes through every regular file in `folder` and returns the folders inside it that couldn't be read. It downloads nothing:
    /// folders macOS shows only as placeholders are skipped, and this thread asks macOS to fail rather than download anything it
    /// would otherwise need.
    @discardableResult
    static func files(in folder: String, _ visit: (UnsafeMutablePointer<FTSENT>) -> Void) throws -> Set<String> {
        let previous = getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD)
        guard setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { _ = setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, max(previous, IOPOL_MATERIALIZE_DATALESS_FILES_DEFAULT)) }
        var arguments: [UnsafeMutablePointer<CChar>?] = [strdup(folder), nil]
        defer { free(arguments[0]) }
        guard let tree = fts_open(&arguments, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, nil) else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { fts_close(tree) }
        var unread: Set<String> = []
        while let entry = fts_read(tree) {
            let kind = Int32(entry.pointee.fts_info)
            switch kind {
            case FTS_DNR, FTS_ERR, FTS_NS:
                let path = String(cString: entry.pointee.fts_path), code = entry.pointee.fts_errno
                guard entry.pointee.fts_level > 0 else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
                // It was removed during the search, or became a placeholder.
                if code == ENOENT || code == EDEADLK { break }
                // When a file's size can't be read, nothing can be said about its folder.
                unread.insert(kind == FTS_NS ? (path as NSString).deletingLastPathComponent : path)
            case FTS_D where entry.pointee.fts_statp.pointee.st_flags & UInt32(SF_DATALESS) != 0:
                fts_set(tree, entry, FTS_SKIP)
            case FTS_F: visit(entry)
            default: break
            }
        }
        // At the end this is 0. Otherwise the search stopped halfway.
        guard errno == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return unread
    }
}

/// Finds the shares this Mac has mounted. The mount list is local, so this never contacts a server.
enum MountedShares {
    static func folders(named share: String) -> [String] {
        var list: UnsafeMutablePointer<statfs>?
        let count = getmntinfo(&list, MNT_NOWAIT)
        guard count > 0, let list else { return [] }
        return (0..<Int(count)).compactMap { index in
            var mount = list[index]
            let source = withUnsafeBytes(of: &mount.f_mntfromname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            let folder = withUnsafeBytes(of: &mount.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            return shareName(source)?.caseInsensitiveCompare(share) == .orderedSame ? folder : nil
        }
    }

    /// `//user@server/Client%20Work` → `Client Work`; nil for local volumes and for mounts of a folder inside a share.
    static func shareName(_ source: String) -> String? {
        guard source.hasPrefix("//") else { return nil }
        let parts = source.dropFirst(2).split(separator: "/", omittingEmptySubsequences: true)
        return parts.count == 2 ? String(parts[1]).removingPercentEncoding : nil
    }
}
