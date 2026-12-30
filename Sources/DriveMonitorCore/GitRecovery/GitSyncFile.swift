import CryptoKit
import Darwin
import Foundation
import zlib

public enum GitSyncFileKind: String, Codable, Equatable, Sendable {
    case looseObject
    case pack
    case index
    case reverseIndex
    case mtimes
    case bitmap
    case promisor
    case commitGraph
    case commitGraphChain
}

public struct VerifiedGitSyncFile: Equatable, Sendable {
    public var path: String
    public var kind: GitSyncFileKind
    public var originalMode: UInt16
    public var temporaryMode: UInt16
    public var inode: UInt64
    public var device: UInt64
}

/// Validates and temporarily changes only the Git files that Git itself creates read-only.
/// The byte contents are never written.
public enum GitSyncFile {
    /// A path is recognized by its shape before any filesystem access. Loose objects use Git's
    /// fan-out directory, and files in `objects/pack` and `objects/info` must use Git's own names.
    public static func kind(for path: String) -> GitSyncFileKind? {
        guard let object = store(for: path)?.object, let name = object.last else { return nil }
        let directory = object.dropLast().joined(separator: "/")
        switch directory {
        case "pack":
            guard let parts = hashedName(name) else { return nil }
            switch (parts.prefix, parts.suffix) {
            case ("pack-", ".pack"): return .pack
            case ("pack-", ".idx"): return .index
            case ("pack-", ".rev"): return .reverseIndex
            case ("pack-", ".mtimes"): return .mtimes
            case ("pack-", ".promisor"): return .promisor
            case ("pack-", ".bitmap"), ("multi-pack-index-", ".bitmap"): return .bitmap
            default: return nil
            }
        case "info":
            return name == "commit-graph" ? .commitGraph : nil
        case "info/commit-graphs":
            if name == "commit-graph-chain" { return .commitGraphChain }
            guard let parts = hashedName(name), parts.prefix == "graph-", parts.suffix == ".graph" else { return nil }
            return .commitGraph
        default:
            return directory.count == 2 && isHash(directory + name) ? .looseObject : nil
        }
    }

    /// Finds the repository whose `.git` folder holds a path, and the path inside its object store.
    /// A submodule's store is in its parent's `.git/modules/<name>/objects`. The name can contain
    /// slashes, and even a folder called `objects`, so the last one marks the store.
    static func store(for path: String) -> (repository: String, object: [String])? {
        guard !path.hasSuffix("/"), let git = path.range(of: "/.git/", options: .backwards) else { return nil }
        let components = path[git.upperBound...].split(separator: "/").map(String.init)
        guard let objects = components.lastIndex(of: "objects"), objects + 1 < components.count,
              objects == 0 || (objects > 1 && components[0] == "modules") else { return nil }
        return (String(path[..<git.lowerBound]), Array(components[(objects + 1)...]))
    }

    /// Splits names such as `pack-<hash>.idx` and `multi-pack-index-<hash>.bitmap`.
    private static func hashedName(_ name: String) -> (prefix: Substring, hash: String, suffix: Substring)? {
        guard let dash = name.lastIndex(of: "-"), let dot = name[dash...].firstIndex(of: ".") else { return nil }
        let hash = String(name[name.index(after: dash)..<dot])
        return isHash(hash) ? (name[...dash], hash, name[dot...]) : nil
    }

    /// Verifies the file through an open descriptor and rechecks its directory entry after journaling.
    public static func verifyAndAddOwnerWrite(
        path: String,
        root: String,
        beforeChange: (VerifiedGitSyncFile) throws -> Void = { _ in }
    ) throws -> VerifiedGitSyncFile {
        let file = try OpenFile(path: path, root: root)
        defer { close(file.descriptor) }
        let info = try metadata(file.descriptor)
        let mode = UInt16(info.st_mode & 0o7777)
        if mode == 0o644 { throw GitSyncRecoveryError.alreadyWritable }
        guard mode == 0o444 else {
            throw invalid("expected mode 0444, found \(modeString(mode))")
        }

        try file.verify(info)
        let verified = VerifiedGitSyncFile(path: file.path, kind: file.kind, originalMode: mode, temporaryMode: 0o644,
                                           inode: info.st_ino, device: deviceID(info))
        try beforeChange(verified)
        try file.checkEntry(info, includingContents: true)
        try file.setMode(verified.temporaryMode)
        return verified
    }

    /// Callers without a recorded inode must establish the file's Git identity from its contents.
    public static func restore(path: String, root: String, originalMode: UInt16, temporaryMode: UInt16) throws {
        try restore(path: path, root: root, originalMode: originalMode, temporaryMode: temporaryMode,
                    recorded: nil, confirmedDownload: true)
    }

    /// Rolls back the journaled inode. A confirmed download may have replaced the directory entry
    /// with another encoding of the same Git object or a sidecar for the same pack.
    public static func restore(path: String, root: String, originalMode: UInt16, temporaryMode: UInt16,
                               inode: UInt64, device: UInt64, confirmedDownload: Bool) throws {
        try restore(path: path, root: root, originalMode: originalMode, temporaryMode: temporaryMode,
                    recorded: (inode, device), confirmedDownload: confirmedDownload)
    }

    private static func restore(path: String, root: String, originalMode: UInt16, temporaryMode: UInt16,
                                recorded: (inode: UInt64, device: UInt64)?, confirmedDownload: Bool) throws {
        guard originalMode == 0o444, temporaryMode == 0o644 else {
            throw GitSyncRecoveryError.restorationRefused("Expected a recorded change from 0444 to 0644.")
        }
        let file = try OpenFile(path: path, root: root)
        defer { close(file.descriptor) }
        let info = try metadata(file.descriptor)
        let isOriginal = recorded?.inode == info.st_ino && recorded?.device == deviceID(info)
        guard isOriginal || confirmedDownload else {
            throw GitSyncRecoveryError.restorationRefused("The path now refers to a different file.")
        }
        let current = UInt16(info.st_mode & 0o7777)
        guard current == originalMode || current == temporaryMode else {
            throw GitSyncRecoveryError.restorationRefused(
                "\(file.path) has mode \(modeString(current))."
            )
        }
        if isOriginal {
            // Revoke the write permission we granted even if an in-place download damaged the bytes.
            try file.checkEntry(info, includingContents: false)
            if current == temporaryMode { try file.setMode(originalMode) }
            if confirmedDownload {
                let restored = try metadata(file.descriptor)
                guard restored.st_mode & 0o7777 == originalMode else {
                    throw GitSyncRecoveryError.restorationRefused("The file mode changed during restoration.")
                }
                try file.verify(restored)
            }
        } else {
            try file.verify(info)
            if current == temporaryMode { try file.setMode(originalMode) }
        }
    }

    public static func modeString(_ mode: UInt16) -> String {
        String(format: "%04o", mode)
    }

    // MARK: - Filesystem identity

    private struct OpenFile {
        let path: String
        let kind: GitSyncFileKind
        let descriptor: Int32
        private let physicalPath: String

        init(path: String, root: String) throws {
            guard let kind = GitSyncFile.kind(for: path) else { throw GitSyncRecoveryError.notAGitObjectOrPack(path) }
            guard path.hasPrefix("/"), root.hasPrefix("/"), !path.utf8.contains(0), !root.utf8.contains(0),
                  !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else {
                throw GitSyncRecoveryError.unsafePath(path)
            }
            let candidate = URL(fileURLWithPath: path).standardizedFileURL.path
            let rootPath = URL(fileURLWithPath: root).standardizedFileURL.path
            guard rootPath != "/", candidate.hasPrefix(rootPath + "/") else {
                throw GitSyncRecoveryError.unsafePath(path)
            }
            // Foundation presents /private/var and /private/tmp using their system aliases.
            // Use the physical spelling for the kernel's no-symlinks check on every open.
            guard let resolved = realpath(candidate, nil) else { throw posixError() }
            defer { free(resolved) }
            self.physicalPath = String(cString: resolved)
            guard URL(fileURLWithPath: physicalPath).standardizedFileURL.path == candidate else {
                throw GitSyncRecoveryError.unsafePath(path)
            }
            self.path = candidate
            self.kind = kind
            self.descriptor = try Self.openReadOnly(physicalPath)
        }

        private static func openReadOnly(_ path: String) throws -> Int32 {
            let fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
            guard fd >= 0 else { throw posixError() }
            return fd
        }

        func verify(_ info: stat) throws {
            try verifyContents(descriptor: descriptor, kind: kind, size: info.st_size, path: path)
            try checkEntry(info, includingContents: true)
        }

        func checkEntry(_ expected: stat, includingContents: Bool) throws {
            // Holding the original descriptor prevents inode reuse. Reopen the name to detect
            // renames, replacements and symlinks, including a swap during the journal callback.
            let entry = try Self.openReadOnly(physicalPath)
            defer { close(entry) }
            let current = try metadata(entry)
            guard current.st_dev == expected.st_dev, current.st_ino == expected.st_ino,
                  current.st_mode == expected.st_mode, current.st_uid == expected.st_uid,
                  current.st_gid == expected.st_gid else {
                throw invalid("the file or its permissions changed at the Git path")
            }
            if includingContents {
                guard current.st_size == expected.st_size,
                      current.st_mtimespec.tv_sec == expected.st_mtimespec.tv_sec,
                      current.st_mtimespec.tv_nsec == expected.st_mtimespec.tv_nsec,
                      current.st_ctimespec.tv_sec == expected.st_ctimespec.tv_sec,
                      current.st_ctimespec.tv_nsec == expected.st_ctimespec.tv_nsec else {
                    throw invalid("the file changed while it was being verified")
                }
            }
        }

        func setMode(_ mode: UInt16) throws {
            guard fchmod(descriptor, mode_t(mode)) == 0 else {
                throw GitSyncRecoveryError.permissionChangeFailed(String(cString: strerror(errno)))
            }
        }
    }

    private static func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    private static func metadata(_ descriptor: Int32) throws -> stat {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw posixError() }
        guard (info.st_mode & S_IFMT) == S_IFREG else { throw GitSyncRecoveryError.notRegularFile }
        guard info.st_uid == getuid() else { throw GitSyncRecoveryError.notOwnedByCurrentUser }
        guard info.st_nlink == 1 else { throw invalid("the file must have one hard link") }
        return info
    }

    private static func deviceID(_ info: stat) -> UInt64 {
        UInt64(UInt32(bitPattern: info.st_dev))
    }

    private static func isHash(_ value: String) -> Bool {
        [40, 64].contains(value.utf8.count) && value.allSatisfy { $0.isASCII && $0.isHexDigit && !$0.isUppercase }
    }

    private static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Content verification

    private static func verifyContents(descriptor: Int32, kind: GitSyncFileKind, size: Int64, path: String) throws {
        let url = URL(fileURLWithPath: path)
        let name = url.lastPathComponent
        // Empty for the single commit graph and the chain, whose fixed names don't identify their contents.
        let expectedName = kind == .looseObject
            ? url.deletingLastPathComponent().lastPathComponent + name
            : hashedName(name)?.hash ?? ""
        let hashLength = expectedName.utf8.count / 2
        switch kind {
        case .looseObject:
            var object = LooseObjectState(hashLength: hashLength, expectedObjectName: expectedName)
            try inflateZlib(descriptor: descriptor) { data in try object.consume(data) }
            try object.finish()
        case .pack:
            guard size >= 12 + hashLength else { throw invalid("the pack is too short") }
            let header = try read(descriptor: descriptor, offset: 0, count: 12)
            guard header.prefix(4) == Data("PACK".utf8) else { throw invalid("bad pack signature") }
            let version = bigEndianUInt32(header.subdata(in: 4..<8))
            guard version == 2 || version == 3 else { throw invalid("unsupported pack version \(version)") }
            let packChecksum = try verifyTrailingChecksum(descriptor: descriptor, size: size, hashLength: hashLength)
            guard hex(packChecksum) == expectedName else {
                throw invalid("the pack name does not match its checksum")
            }
        case .index:
            guard size >= 8 + 256 * 4 + hashLength * 2 else { throw invalid("the index is too short") }
            let header = try read(descriptor: descriptor, offset: 0, count: 8)
            guard header.prefix(4) == Data([0xff, 0x74, 0x4f, 0x63]),
                  bigEndianUInt32(header.subdata(in: 4..<8)) == 2 else {
                throw invalid("unsupported index format")
            }
            let fanout = try read(descriptor: descriptor, offset: 8, count: 256 * 4)
            var previous: UInt32 = 0
            for index in 0..<256 {
                let value = bigEndianUInt32(fanout.subdata(in: (index * 4)..<(index * 4 + 4)))
                guard value >= previous else { throw invalid("the index fan-out table is invalid") }
                previous = value
            }
            let tableEnd = Int64(8 + 256 * 4) + Int64(previous) * Int64(hashLength + 8)
            let largeOffsets = size - Int64(hashLength * 2) - tableEnd
            guard largeOffsets >= 0, largeOffsets % 8 == 0, largeOffsets / 8 <= Int64(previous) else {
                throw invalid("the index size does not match its fan-out table")
            }
            try verifySidecarChecksums(descriptor: descriptor, size: size, hashLength: hashLength, packName: expectedName)
        case .reverseIndex, .mtimes:
            let entryBytes = size - Int64(12 + hashLength * 2)
            guard entryBytes >= 0, entryBytes % 4 == 0 else { throw invalid("invalid \(kind.rawValue) length") }
            let header = try read(descriptor: descriptor, offset: 0, count: 12)
            let signature = kind == .reverseIndex ? "RIDX" : "MTME"
            guard header.prefix(4) == Data(signature.utf8),
                  bigEndianUInt32(header.subdata(in: 4..<8)) == 1 else {
                throw invalid("unsupported \(kind.rawValue) format")
            }
            let hashVersion = bigEndianUInt32(header.subdata(in: 8..<12))
            guard (hashVersion == 1 && hashLength == 20) || (hashVersion == 2 && hashLength == 32) else {
                throw invalid("the \(kind.rawValue) hash does not match its filename")
            }
            try verifySidecarChecksums(descriptor: descriptor, size: size, hashLength: hashLength, packName: expectedName)
        case .bitmap:
            guard size >= 12 + 2 * hashLength else { throw invalid("the bitmap is too short") }
            let header = try read(descriptor: descriptor, offset: 0, count: 12 + hashLength)
            guard header.prefix(6) == Data("BITM".utf8) + Data([0, 1]) else { throw invalid("unsupported bitmap format") }
            guard hex(header.suffix(hashLength)) == expectedName else {
                throw invalid("the filename does not match the embedded pack checksum")
            }
            try verifyTrailingChecksum(descriptor: descriptor, size: size, hashLength: hashLength)
        case .commitGraph:
            try verifyCommitGraph(descriptor: descriptor, size: size, expectedName: expectedName)
        case .commitGraphChain:
            // Git stores no checksum here. Every line must be the whole hash of a different graph.
            let hashes = try lines(descriptor: descriptor, size: size, limit: 64 * 1024)
            guard let first = hashes.first, hashes.allSatisfy({ isHash($0) && $0.utf8.count == first.utf8.count }),
                  Set(hashes).count == hashes.count else {
                throw invalid("the commit graph chain is malformed")
            }
        case .promisor:
            // Git stores no checksum here either. The file is empty or lists the objects and refs it fetched.
            guard try lines(descriptor: descriptor, size: size, limit: 16 * 1024 * 1024).allSatisfy({ line in
                let fields = line.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false)
                return fields.count == 2 && isHash(String(fields[0])) && !fields[1].isEmpty
            }) else { throw invalid("the promisor list is malformed") }
        }
    }

    private static func verifyCommitGraph(descriptor: Int32, size: Int64, expectedName: String) throws {
        guard size >= 8 else { throw invalid("the commit graph is too short") }
        let header = try read(descriptor: descriptor, offset: 0, count: 8)
        let hashLengths: [UInt8: Int] = [1: 20, 2: 32]
        guard header.prefix(5) == Data("CGPH".utf8) + Data([1]), let hashLength = hashLengths[header[5]] else {
            throw invalid("unsupported commit graph format")
        }
        // Each entry is a chunk's name and offset. A final entry gives the offset of the checksum.
        let tableEnd = 8 + 12 * (Int64(header[6]) + 1)
        let checksumStart = size - Int64(hashLength)
        guard tableEnd <= checksumStart else { throw invalid("the commit graph is too short") }
        let table = try read(descriptor: descriptor, offset: 8, count: Int(tableEnd) - 8)
        let offsets = stride(from: 4, to: table.count, by: 12).map { entry in
            table[entry..<(entry + 8)].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        }
        guard offsets.first == UInt64(tableEnd), offsets.last == UInt64(checksumStart),
              zip(offsets, offsets.dropFirst()).allSatisfy({ $0 <= $1 }) else {
            throw invalid("the commit graph's size does not match its chunk table")
        }
        let checksum = try verifyTrailingChecksum(descriptor: descriptor, size: size, hashLength: hashLength)
        guard expectedName.isEmpty || hex(checksum) == expectedName else {
            throw invalid("the commit graph's name does not match its checksum")
        }
    }

    /// Git ends every line with a newline, so text without one was cut short.
    private static func lines(descriptor: Int32, size: Int64, limit: Int64) throws -> [String] {
        guard size > 0 else { return [] }
        guard size <= limit else { throw invalid("the file is too large") }
        let data = try read(descriptor: descriptor, offset: 0, count: Int(size))
        let newline = UInt8(ascii: "\n")
        guard data.last == newline else { throw invalid("the last line is incomplete") }
        // Split bytes, because Swift treats a carriage return and newline as a single character.
        return data.dropLast().split(separator: newline, omittingEmptySubsequences: false)
            .map { String(decoding: $0, as: UTF8.self) }
    }

    private static func verifySidecarChecksums(descriptor: Int32, size: Int64, hashLength: Int, packName: String) throws {
        let pack = try read(descriptor: descriptor, offset: size - Int64(hashLength * 2), count: hashLength)
        guard hex(pack) == packName else { throw invalid("the filename does not match the embedded pack checksum") }
        try verifyTrailingChecksum(descriptor: descriptor, size: size, hashLength: hashLength)
    }

    private static func invalid(_ reason: String) -> GitSyncRecoveryError {
        .invalidGitFile(reason)
    }

    private static func bigEndianUInt32(_ data: Data) -> UInt32 {
        data.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
    }

    @discardableResult
    private static func verifyTrailingChecksum(descriptor: Int32, size: Int64, hashLength: Int) throws -> Data {
        let bodyLength = size - Int64(hashLength)
        guard bodyLength >= 0 else { throw invalid("the checksum is missing") }
        let expected = try read(descriptor: descriptor, offset: bodyLength, count: hashLength)
        var sha1 = Insecure.SHA1()
        var sha256 = SHA256()
        var remaining = bodyLength
        var offset: Int64 = 0
        while remaining > 0 {
            let chunk = try read(descriptor: descriptor, offset: offset, count: Int(min(remaining, 1024 * 1024)))
            if hashLength == 20 { sha1.update(data: chunk) } else { sha256.update(data: chunk) }
            offset += Int64(chunk.count)
            remaining -= Int64(chunk.count)
        }
        let actual = hashLength == 20 ? Data(sha1.finalize()) : Data(sha256.finalize())
        guard actual == expected else { throw invalid("the checksum does not match its contents") }
        return expected
    }

    private static func read(descriptor: Int32, offset: Int64, count: Int) throws -> Data {
        guard count > 0, lseek(descriptor, off_t(offset), SEEK_SET) >= 0 else {
            throw invalid("the file could not be read")
        }
        var data = Data(count: count)
        var filled = 0
        while filled < count {
            let amount = data.withUnsafeMutableBytes { raw in
                Darwin.read(descriptor, raw.baseAddress!.advanced(by: filled), count - filled)
            }
            guard amount > 0 else { throw invalid("the file ended unexpectedly") }
            filled += amount
        }
        return data
    }

    private static func inflateZlib(descriptor: Int32, consume: (Data) throws -> Void) throws {
        guard lseek(descriptor, 0, SEEK_SET) >= 0 else { throw invalid("the object could not be read") }
        var stream = z_stream()
        guard inflateInit_(&stream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw invalid("the object's zlib stream could not be opened")
        }
        defer { inflateEnd(&stream) }

        var input = [UInt8](repeating: 0, count: 64 * 1024)
        var output = [UInt8](repeating: 0, count: 64 * 1024)
        var reachedEnd = false
        while !reachedEnd {
            let inputCount = input.withUnsafeMutableBytes { raw in
                Darwin.read(descriptor, raw.baseAddress!, raw.count)
            }
            guard inputCount >= 0 else { throw invalid("the object could not be read") }
            if inputCount == 0 { break }
            try input.withUnsafeMutableBytes { raw in
                stream.next_in = raw.baseAddress?.assumingMemoryBound(to: Bytef.self)
                stream.avail_in = uInt(inputCount)
                repeat {
                    var status: Int32 = Z_OK
                    let produced = output.withUnsafeMutableBytes { out -> Int in
                        stream.next_out = out.baseAddress?.assumingMemoryBound(to: Bytef.self)
                        stream.avail_out = uInt(out.count)
                        status = inflate(&stream, Z_NO_FLUSH)
                        return out.count - Int(stream.avail_out)
                    }
                    if produced > 0 {
                        try consume(Data(output.prefix(produced)))
                    }
                    if status == Z_STREAM_END {
                        guard stream.avail_in == 0 else { throw invalid("the object has trailing compressed data") }
                        reachedEnd = true
                        break
                    }
                    if status == Z_BUF_ERROR && stream.avail_in == 0 { break }
                    guard status == Z_OK else { throw invalid("the object's zlib stream is corrupt") }
                } while stream.avail_in > 0 || stream.avail_out == 0
            }
        }
        guard reachedEnd else { throw invalid("the object's zlib stream ended early") }
        var extra: UInt8 = 0
        guard Darwin.read(descriptor, &extra, 1) == 0 else { throw invalid("the object has trailing data") }
    }
}

private struct LooseObjectState {
    let hashLength: Int
    let expectedObjectName: String
    var header = Data()
    var parsed: (type: String, size: UInt64)?
    var contentBytes: UInt64 = 0
    var sha1 = Insecure.SHA1()
    var sha256 = SHA256()

    mutating func consume(_ data: Data) throws {
        if hashLength == 20 { sha1.update(data: data) } else { sha256.update(data: data) }
        if parsed != nil {
            contentBytes += UInt64(data.count)
        } else if let zero = data.firstIndex(of: 0) {
            header.append(data.prefix(zero))
            guard header.count <= 1024 else { throw GitSyncRecoveryError.invalidGitFile("the object header is too long") }
            parsed = try parseHeader(header)
            contentBytes += UInt64(data.count - zero - 1)
        } else {
            header.append(data)
            guard header.count <= 1024 else { throw GitSyncRecoveryError.invalidGitFile("the object header is too long") }
        }
        if let size = parsed?.size, contentBytes > size {
            throw GitSyncRecoveryError.invalidGitFile("the object is larger than its header declares")
        }
    }

    mutating func finish() throws {
        guard let parsed else { throw GitSyncRecoveryError.invalidGitFile("the object header is incomplete") }
        guard ["blob", "tree", "commit", "tag"].contains(parsed.type) else {
            throw GitSyncRecoveryError.invalidGitFile("unsupported object type \(parsed.type)")
        }
        guard contentBytes == parsed.size else {
            throw GitSyncRecoveryError.invalidGitFile("the object size does not match its header")
        }
        let digest = hashLength == 20 ? Data(sha1.finalize()) : Data(sha256.finalize())
        let actualName = digest.map({ String(format: "%02x", $0) }).joined()
        guard actualName == expectedObjectName else {
            throw GitSyncRecoveryError.invalidGitFile("the object name does not match its contents")
        }
    }

    private func parseHeader(_ data: Data) throws -> (String, UInt64) {
        guard let text = String(data: data, encoding: .ascii) else {
            throw GitSyncRecoveryError.invalidGitFile("the object header is not ASCII")
        }
        let pieces = text.split(separator: " ", omittingEmptySubsequences: false)
        guard pieces.count == 2, let type = pieces.first.map(String.init),
              let size = UInt64(pieces[1]), !pieces[1].isEmpty,
              pieces[1].allSatisfy(\.isNumber), pieces[1] == "0" || pieces[1].first != "0" else {
            throw GitSyncRecoveryError.invalidGitFile("the object header is malformed")
        }
        return (type, size)
    }
}
