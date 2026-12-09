import Darwin
import Foundation

public struct GitRepositoryDiscoveryResult: Equatable, Sendable {
    public let repositories: [URL]
    public let inaccessibleCount: Int
    public let gitFileCount: Int

    public init(repositories: [URL], inaccessibleCount: Int, gitFileCount: Int) {
        self.repositories = repositories
        self.inaccessibleCount = inaccessibleCount
        self.gitFileCount = gitFileCount
    }
}

public enum GitRepositoryDiscovery {
    private enum Marker { case repository, gitFile, none }
    private static let directoryFlags = O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC

    @concurrent
    public static func scan(in folder: URL) async throws -> GitRepositoryDiscoveryResult {
        try Task.checkCancellation()
        let root = try physicalRoot(folder)
        var pending = [root]
        var repositories: [URL] = []
        var inaccessibleCount = 0
        var gitFileCount = 0

        while let path = pending.popLast() {
            try Task.checkCancellation()
            let fd = open(path, O_RDONLY | directoryFlags)
            guard fd >= 0 else {
                if path == root { throw posixError() }
                inaccessibleCount += 1
                continue
            }
            guard let stream = fdopendir(fd) else {
                let error = posixError()
                close(fd)
                if path == root { throw error }
                inaccessibleCount += 1
                continue
            }
            defer { closedir(stream) }

            do {
                switch try marker(in: fd) {
                case .repository:
                    repositories.append(URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL)
                case .gitFile: gitFileCount += 1
                case .none: break
                }
            } catch {
                inaccessibleCount += 1
            }

            // Directory entries give us their type on most volumes. Finder aliases are
            // regular files, and neither they nor symlinks are candidates for descent.
            while true {
                try Task.checkCancellation()
                errno = 0
                guard let entry = readdir(stream) else {
                    if errno != 0 { inaccessibleCount += 1 }
                    break
                }
                let type = Int32(entry.pointee.d_type)
                guard type == DT_DIR || type == DT_UNKNOWN else { continue }
                let name = withUnsafeBytes(of: entry.pointee.d_name) {
                    String(bytes: $0.prefix(Int(entry.pointee.d_namlen)), encoding: .utf8)
                }
                guard let name else {
                    inaccessibleCount += 1
                    continue
                }
                guard name != ".", name != "..", !isGitDirectoryName(name) else { continue }
                do {
                    if type == DT_UNKNOWN, try fileType(name, in: fd) != S_IFDIR { continue }
                    pending.append(path + "/" + name)
                } catch {
                    inaccessibleCount += 1
                }
            }
        }
        repositories.sort { $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) }
        try Task.checkCancellation()
        return GitRepositoryDiscoveryResult(repositories: repositories, inaccessibleCount: inaccessibleCount,
                                            gitFileCount: gitFileCount)
    }

    /// Recheck the selected working directory immediately before saving its authorization.
    static func validateRepository(_ directory: URL) throws {
        let path = try physicalRoot(directory)
        let fd = open(path, O_SEARCH | directoryFlags)
        guard fd >= 0 else { throw posixError() }
        defer { close(fd) }
        guard try marker(in: fd) == .repository else {
            throw GitSyncRecoveryError.invalidGitFile("No supported Git repository at \(directory.path).")
        }
    }

    private static func physicalRoot(_ directory: URL) throws -> String {
        guard !directory.path.utf8.contains(0), !directory.pathComponents.contains(".."),
              !directory.pathComponents.contains(where: isGitDirectoryName) else {
            throw GitSyncRecoveryError.unsafePath(directory.path)
        }
        let path = try GitSyncRecoveryService.authorizedRoot(directory)
        // Foundation spells /private/var and /private/tmp using their system aliases.
        // Reopen the physical spelling so the kernel can reject symlinks in every component.
        guard let resolved = realpath(path, nil) else { throw posixError() }
        defer { free(resolved) }
        let physical = String(cString: resolved)
        guard URL(fileURLWithPath: physical).standardizedFileURL.path == path else {
            throw GitSyncRecoveryError.unsafePath(path)
        }
        return physical
    }

    private static func isGitDirectoryName(_ name: String) -> Bool {
        name.caseInsensitiveCompare(".git") == .orderedSame
    }

    private static func marker(in directory: Int32) throws -> Marker {
        let type = try fileType(".git", in: directory)
        if type == S_IFREG { return .gitFile }
        guard type == S_IFDIR else { return .none }
        let git = openat(directory, ".git", O_SEARCH | directoryFlags)
        guard git >= 0 else { throw posixError() }
        defer { close(git) }
        guard try fileType("objects", in: git) == S_IFDIR,
              try fileType("HEAD", in: git) == S_IFREG,
              try !isFinderAlias("HEAD", in: git) else { return .none }
        return .repository
    }

    private static func fileType(_ name: String, in directory: Int32) throws -> mode_t? {
        var info = stat()
        guard fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return nil }
            throw posixError()
        }
        return info.st_mode & S_IFMT
    }

    private static func isFinderAlias(_ name: String, in directory: Int32) throws -> Bool {
        var attributes = attrlist()
        attributes.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attributes.commonattr = attrgroup_t(ATTR_CMN_FNDRINFO)
        // getattrlistat prefixes the 32-byte FinderInfo with its UInt32 result size.
        // The alias flag is the high bit of the big-endian Finder flags at offset 8.
        var buffer = [UInt8](repeating: 0, count: 4 + 32)
        let size = buffer.count
        guard getattrlistat(directory, name, &attributes, &buffer, size, UInt(FSOPT_NOFOLLOW)) == 0 else {
            throw posixError()
        }
        return buffer[4 + 8] & 0x80 != 0
    }

    private static func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
