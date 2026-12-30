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
}

enum EmptyFileSearch {
    /// Every regular file of 0 bytes in `folder`. It downloads nothing: folders macOS shows only as placeholders are skipped,
    /// and this thread asks macOS to fail rather than download anything it would otherwise need.
    static func files(in folder: String) throws -> [String] {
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
        var found: [String] = []
        while let entry = fts_read(tree) {
            switch Int32(entry.pointee.fts_info) {
            case FTS_DNR where entry.pointee.fts_level == 0, FTS_ERR where entry.pointee.fts_level == 0, FTS_NS where entry.pointee.fts_level == 0:
                throw POSIXError(POSIXErrorCode(rawValue: entry.pointee.fts_errno) ?? .EIO)
            case FTS_D where entry.pointee.fts_statp.pointee.st_flags & UInt32(SF_DATALESS) != 0:
                fts_set(tree, entry, FTS_SKIP)
            case FTS_F where entry.pointee.fts_statp.pointee.st_size == 0:
                let path = String(cString: entry.pointee.fts_path)
                if !path.contains(".__requeued-") { found.append(path) }
            default: break
            }
        }
        return found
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
