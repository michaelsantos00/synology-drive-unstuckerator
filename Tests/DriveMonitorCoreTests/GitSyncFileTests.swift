import CryptoKit
import Darwin
import Foundation
import Testing
import zlib
@testable import DriveMonitorCore

private struct StopBeforeChange: Error {}

private func zlibCompress(_ data: Data) throws -> Data {
    var stream = z_stream()
    guard deflateInit_(&stream, Z_DEFAULT_COMPRESSION, ZLIB_VERSION,
                       Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
        throw CocoaError(.coderInvalidValue)
    }
    defer { deflateEnd(&stream) }
    let bound = Int(deflateBound(&stream, uLong(data.count)))
    var output = [UInt8](repeating: 0, count: bound)
    let written = data.withUnsafeBytes { source in
        output.withUnsafeMutableBytes { destination -> Int in
            stream.next_in = UnsafeMutablePointer<Bytef>(
                mutating: source.bindMemory(to: Bytef.self).baseAddress
            )
            stream.avail_in = uInt(source.count)
            stream.next_out = destination.bindMemory(to: Bytef.self).baseAddress
            stream.avail_out = uInt(destination.count)
            guard deflate(&stream, Z_FINISH) == Z_STREAM_END else { return -1 }
            return Int(stream.total_out)
        }
    }
    guard written >= 0 else { throw CocoaError(.coderInvalidValue) }
    return Data(output.prefix(written))
}

private final class Clock: @unchecked Sendable {
    var date: Date
    init(_ date: Date? = nil) {
        if let date { self.date = date }
        else {
            var components = DateComponents()
            components.year = 2026
            components.month = 12
            components.day = 8
            components.hour = 22
            components.minute = 29
            components.second = 0
            self.date = Calendar.current.date(from: components)!
        }
    }
}

private struct GitFixture {
    let root: URL

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("git-sync-tests-", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }

    func objectPath(raw: Data, sha256: Bool = false) -> URL {
        let digest: String
        if sha256 {
            digest = SHA256.hash(data: raw).map { String(format: "%02x", $0) }.joined()
        } else {
            digest = Insecure.SHA1.hash(data: raw).map { String(format: "%02x", $0) }.joined()
        }
        let directory = root.appendingPathComponent(".git/objects/" + digest.prefix(2), isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent(String(digest.dropFirst(2)))
    }

    func writeObject(raw: Data, sha256: Bool = false) throws -> URL {
        let url = objectPath(raw: raw, sha256: sha256)
        let compressed = try zlibCompress(raw)
        try compressed.write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: url.path)
        return url
    }

    func packFile(extension ext: String, body: Data, nameDigest: String? = nil) throws -> URL {
        let digest = nameDigest ?? Insecure.SHA1.hash(data: body).map { String(format: "%02x", $0) }.joined()
        let directory = root.appendingPathComponent(".git/objects/pack", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("pack-\(digest).\(ext)")
        try body.write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: url.path)
        return url
    }

    func mode(_ url: URL) -> UInt16? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        return UInt16(info.st_mode & 0o7777)
    }

    func restore(_ record: VerifiedGitSyncFile, confirmedDownload: Bool) throws {
        try GitSyncFile.restore(path: record.path, root: root.path,
                                originalMode: record.originalMode, temporaryMode: record.temporaryMode,
                                inode: record.inode, device: record.device, confirmedDownload: confirmedDownload)
    }

    func replace(_ url: URL, with bytes: Data, mode: UInt16) throws -> URL {
        let previous = root.appendingPathComponent("previous-object")
        try FileManager.default.moveItem(at: url, to: previous)
        try bytes.write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        return previous
    }

    func overwriteInPlace(_ url: URL, with bytes: Data) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: bytes)
    }

    // Empty, byte-aligned, nonfinal DEFLATE stored blocks change the encoding without changing
    // the object. A long sequence can consume a full input buffer without producing any output.
    func compressedWithEmptyBlocks(_ raw: Data, count: Int) throws -> Data {
        let compressed = try zlibCompress(raw)
        var padded = Data(compressed.prefix(2)) // zlib header
        for _ in 0..<count { padded.append(contentsOf: [0, 0, 0, 0xff, 0xff]) }
        padded.append(compressed.dropFirst(2))
        return padded
    }

    func commit(_ message: String, in repository: String = ".") throws {
        try git(["-C", repository, "-c", "user.name=Test", "-c", "user.email=test@example.com",
                 "commit", "--allow-empty", "-qm", message])
    }

    /// Everything Git created read-only, which is what Synology cannot replace.
    func readOnlyFiles(in directory: String) throws -> [URL] {
        let url = root.appendingPathComponent(directory, isDirectory: true)
        let contents = try #require(FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil))
        return contents.compactMap { ($0 as? URL)?.standardizedFileURL }.filter { mode($0) == 0o444 }
    }

    @discardableResult
    func git(_ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.currentDirectoryURL = root
        process.arguments = arguments
        // Git before 2.41, which older Xcodes include, writes reverse indexes only when asked.
        process.environment = ["PATH": "/usr/bin:/bin", "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
                               "GIT_CONFIG_COUNT": "1", "GIT_CONFIG_KEY_0": "pack.writeReverseIndex", "GIT_CONFIG_VALUE_0": "true"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let message = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard process.terminationStatus == 0 else {
            throw NSError(domain: "GitFixture", code: Int(process.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey: "git \(arguments.joined(separator: " ")) failed. \(message)"])
        }
        return message
    }
}

@Suite struct GitSyncFileTests {
    @Test func verifiesSHA1AndSHA256LooseObjectsWithoutChangingThem() throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        for sha256 in [false, true] {
            let raw = Data("blob 5\0hello".utf8)
            let url = try fixture.writeObject(raw: raw, sha256: sha256)
            #expect(GitSyncFile.kind(for: url.path) == .looseObject)
            #expect(throws: StopBeforeChange.self) {
                try GitSyncFile.verifyAndAddOwnerWrite(path: url.path, root: fixture.root.path) { _ in
                    throw StopBeforeChange()
                }
            }
            #expect(fixture.mode(url) == 0o444)
        }
    }

    @Test func rejectsAnObjectWhoseNameDoesNotMatchItsContents() throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let raw = Data("blob 5\0hello".utf8)
        let url = try fixture.writeObject(raw: raw)
        let corrupt = try zlibCompress(Data("blob 5\0jello".utf8))
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        try corrupt.write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: url.path)
        #expect(throws: GitSyncRecoveryError.self) {
            try GitSyncFile.verifyAndAddOwnerWrite(path: url.path, root: fixture.root.path) { _ in
                throw StopBeforeChange()
            }
        }
        #expect(fixture.mode(url) == 0o444)
    }

    @Test func verifiesPackIndexAndReverseIndexChecksums() throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }

        var packBody = Data("PACK".utf8)
        packBody.append(contentsOf: [0, 0, 0, 2, 0, 0, 0, 0])
        let packDigest = Data(Insecure.SHA1.hash(data: packBody))
        let packName = packDigest.map { String(format: "%02x", $0) }.joined()
        let pack = try fixture.packFile(extension: "pack", body: packBody + packDigest, nameDigest: packName)
        #expect(GitSyncFile.kind(for: pack.path) == .pack)
        #expect(throws: StopBeforeChange.self) {
            try GitSyncFile.verifyAndAddOwnerWrite(path: pack.path, root: fixture.root.path) { _ in throw StopBeforeChange() }
        }

        var indexBody = Data([0xff, 0x74, 0x4f, 0x63, 0, 0, 0, 2])
        indexBody.append(Data(repeating: 0, count: 256 * 4))
        indexBody.append(packDigest)
        let indexDigest = Data(Insecure.SHA1.hash(data: indexBody))
        let index = try fixture.packFile(extension: "idx", body: indexBody + indexDigest, nameDigest: packName)
        #expect(GitSyncFile.kind(for: index.path) == .index)
        #expect(throws: StopBeforeChange.self) {
            try GitSyncFile.verifyAndAddOwnerWrite(path: index.path, root: fixture.root.path) { _ in throw StopBeforeChange() }
        }

        var reverseBody = Data("RIDX".utf8)
        reverseBody.append(contentsOf: [0, 0, 0, 1, 0, 0, 0, 1])
        reverseBody.append(packDigest)
        let reverseDigest = Data(Insecure.SHA1.hash(data: reverseBody))
        let reverse = try fixture.packFile(extension: "rev", body: reverseBody + reverseDigest, nameDigest: packName)
        #expect(GitSyncFile.kind(for: reverse.path) == .reverseIndex)
        #expect(throws: StopBeforeChange.self) {
            try GitSyncFile.verifyAndAddOwnerWrite(path: reverse.path, root: fixture.root.path) { _ in throw StopBeforeChange() }
        }

        var mtimesBody = Data("MTME".utf8)
        mtimesBody.append(contentsOf: [0, 0, 0, 1, 0, 0, 0, 1])
        mtimesBody.append(packDigest)
        let mtimesDigest = Data(Insecure.SHA1.hash(data: mtimesBody))
        let mtimes = try fixture.packFile(extension: "mtimes", body: mtimesBody + mtimesDigest, nameDigest: packName)
        #expect(GitSyncFile.kind(for: mtimes.path) == .mtimes)
        #expect(throws: StopBeforeChange.self) {
            try GitSyncFile.verifyAndAddOwnerWrite(path: mtimes.path, root: fixture.root.path) { _ in throw StopBeforeChange() }
        }
    }

    @Test(arguments: ["sha1", "sha256"])
    func verifiesFilesWrittenByGitRepack(format: String) throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        try fixture.git(["init", "--quiet", "--template=", "--shared=0644", "--object-format=\(format)"])
        let payload = fixture.root.appendingPathComponent("payload")
        // Cross both the loose-object 64 KiB buffers and the pack checksum's 1 MiB read boundary.
        var state: UInt32 = 7
        let blob = Data((0..<(1024 * 1024 + 31)).map { _ -> UInt8 in
            state = state &* 1_664_525 &+ 1_013_904_223
            return UInt8(truncatingIfNeeded: state >> 24)
        })
        try blob.write(to: payload)
        let id = try fixture.git(["hash-object", "-w", "payload"])
        let loose = fixture.root.appendingPathComponent(".git/objects/\(id.prefix(2))/\(id.dropFirst(2))")
        let record = try GitSyncFile.verifyAndAddOwnerWrite(path: loose.path, root: fixture.root.path)
        try fixture.restore(record, confirmedDownload: true)
        #expect(fixture.mode(loose) == 0o444)

        try fixture.git(["update-ref", "refs/tags/test-blob", id])
        try Data("unreachable".utf8).write(to: payload)
        try fixture.git(["hash-object", "-w", "payload"])
        try fixture.git(["repack", "--cruft", "-d", "-q"])
        let directory = fixture.root.appendingPathComponent(".git/objects/pack")
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        #expect(Set(files.map(\.pathExtension)) == ["pack", "idx", "rev", "mtimes"])
        for url in files {
            let before = try Data(contentsOf: url)
            let verified = try GitSyncFile.verifyAndAddOwnerWrite(path: url.path, root: fixture.root.path)
            try fixture.restore(verified, confirmedDownload: true)
            #expect(fixture.mode(url) == 0o444)
            #expect(try Data(contentsOf: url) == before)
        }
    }

    @Test(arguments: ["sha1", "sha256"])
    func verifiesEveryReadOnlyFileGitWritesToAStore(format: String) throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        try fixture.git(["init", "--quiet", "--template=", "--object-format=\(format)", "source"])
        try fixture.git(["-C", "source", "config", "uploadpack.allowFilter", "true"])
        try fixture.commit("one", in: "source")
        try fixture.git(["-C", "source", "repack", "-adbq"])
        try fixture.git(["-C", "source", "commit-graph", "write", "--reachable"])
        try verifyReadOnlyFiles(in: "source", of: fixture, kinds: [.pack, .index, .reverseIndex, .bitmap, .commitGraph])

        // Partial clones mark their packs with .promisor files. Split graphs replace the single
        // file with a chain that lists one graph per layer.
        try fixture.git(["clone", "--quiet", "--filter=blob:none", "file://\(fixture.root.path)/source", "clone"])
        try fixture.git(["-C", "clone", "repack", "-adq"])
        try fixture.git(["-C", "clone", "commit-graph", "write", "--reachable", "--split=replace"])
        try fixture.commit("two", in: "clone")
        try fixture.git(["-C", "clone", "commit-graph", "write", "--reachable", "--split=no-merge"])
        try fixture.git(["-C", "clone", "repack", "-dq"])
        try fixture.git(["-C", "clone", "multi-pack-index", "write", "--bitmap"])
        try fixture.commit("three", in: "clone")
        let names = try fixture.readOnlyFiles(in: "clone/.git/objects").map(\.lastPathComponent)
        #expect(names.filter { $0.hasSuffix(".graph") }.count == 2)
        #expect(names.contains { $0.hasPrefix("multi-pack-index-") && $0.hasSuffix(".bitmap") })
        try verifyReadOnlyFiles(in: "clone", of: fixture, kinds: [.looseObject, .pack, .index, .reverseIndex,
                                                                  .promisor, .bitmap, .commitGraph, .commitGraphChain])
    }

    private func verifyReadOnlyFiles(in repository: String, of fixture: GitFixture, kinds: Set<GitSyncFileKind>) throws {
        let files = try fixture.readOnlyFiles(in: repository + "/.git/objects")
        #expect(files.filter { GitSyncFile.kind(for: $0.path) == nil }.isEmpty)
        #expect(Set(files.compactMap { GitSyncFile.kind(for: $0.path) }) == kinds)
        for url in files {
            let before = try Data(contentsOf: url)
            let verified = try GitSyncFile.verifyAndAddOwnerWrite(path: url.path, root: fixture.root.path)
            #expect(fixture.mode(url) == 0o644)
            try fixture.restore(verified, confirmedDownload: true)
            #expect(fixture.mode(url) == 0o444)
            #expect(try Data(contentsOf: url) == before)
        }
    }

    @Test(arguments: [40, 64])
    func recognizesOnlyExactStorePaths(hashLength: Int) {
        let hash = String(repeating: "1a", count: hashLength / 2)
        func kind(_ path: String) -> GitSyncFileKind? {
            GitSyncFile.kind(for: "/Code/App/.git/" + path.replacingOccurrences(of: "HASH", with: hash)
                .replacingOccurrences(of: "OBJECT", with: "1a/" + hash.dropFirst(2)))
        }
        for (path, expected) in [
            ("objects/info/commit-graph", GitSyncFileKind.commitGraph),
            ("objects/info/commit-graphs/graph-HASH.graph", .commitGraph),
            ("objects/info/commit-graphs/commit-graph-chain", .commitGraphChain),
            ("objects/pack/pack-HASH.bitmap", .bitmap),
            ("objects/pack/multi-pack-index-HASH.bitmap", .bitmap),
            ("objects/pack/pack-HASH.promisor", .promisor),
            ("modules/lib/objects/OBJECT", .looseObject),
            ("modules/lib/modules/nested/objects/info/commit-graph", .commitGraph),
            // A submodule's name is its path, and that can contain a folder called "objects".
            ("modules/vendor/objects/objects/pack/pack-HASH.idx", .index),
        ] {
            #expect(kind(path) == expected, "\(path)")
        }
        for path in ["objects/info/packs", "objects/info/alternates", "objects/info/commit-graph.lock",
                     "objects/info/commit-graphs/commit-graph", "objects/info/commit-graphs/graph-xyz.graph",
                     "objects/info/commit-graphs/pack-HASH.graph", "objects/pack/multi-pack-index",
                     "objects/pack/multi-pack-index-HASH.pack", "objects/pack/pack-HASH.keep",
                     "objects/pack/pack-HASH.idx.tmp", "objects/pack/graph-HASH.graph", "objects/pack/commit-graph",
                     "modules/objects/OBJECT", "modules/lib/info/commit-graph", "modules/lib/objects",
                     "hooks/objects/OBJECT", "lfs/objects/OBJECT"] {
            #expect(kind(path) == nil, "\(path)")
        }
    }

    @Test func rejectsDamagedOrMisnamedGraphsBitmapsAndLists() throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        try fixture.git(["init", "--quiet", "--template=", "--object-format=sha1"])
        try fixture.commit("one")
        try fixture.git(["repack", "-adbq"])
        try fixture.git(["commit-graph", "write", "--reachable"])
        let store = fixture.root.appendingPathComponent(".git/objects")
        let graph = try Data(contentsOf: store.appendingPathComponent("info/commit-graph"))
        let bitmapURL = try #require(try fixture.readOnlyFiles(in: ".git/objects/pack").first { $0.pathExtension == "bitmap" })
        let bitmap = try Data(contentsOf: bitmapURL)
        var damagedGraph = graph, damagedBitmap = bitmap
        damagedGraph[graph.count / 2] ^= 1
        damagedBitmap[bitmap.count - 21] ^= 1
        // The checksum is right, but the only chunk-table entry points past the end of the file.
        let badTable = Data("CGPH".utf8) + Data([1, 1, 0, 0]) + Data(repeating: 0, count: 11) + Data([99])
        let hash = String(repeating: "1a", count: 20)
        let chain = "info/commit-graphs/commit-graph-chain", promisor = "pack/pack-\(hash).promisor"
        for (path, bytes) in [
            ("info/commit-graph", damagedGraph), ("info/commit-graph", Data(graph.dropLast())), ("info/commit-graph", Data()),
            ("info/commit-graph", badTable + Data(Insecure.SHA1.hash(data: badTable))),
            ("info/commit-graphs/graph-\(hash).graph", graph),
            ("pack/" + bitmapURL.lastPathComponent, damagedBitmap), ("pack/pack-\(hash).bitmap", bitmap),
            (chain, Data()), (chain, Data(hash.utf8)), (chain, Data((hash.uppercased() + "\n").utf8)),
            (chain, Data((hash + "\r\n").utf8)), (chain, Data((hash + "\n\n").utf8)),
            (chain, Data((hash + "\n" + hash + "\n").utf8)), (chain, Data((hash + "\n" + hash + "1a1a\n").utf8)),
            (promisor, Data("not a list of objects\n".utf8)), (promisor, Data((hash + "\n").utf8)),
            (promisor, Data((hash + " refs/heads/main").utf8)),
        ] {
            let url = store.appendingPathComponent(path)
            try? FileManager.default.removeItem(at: url)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: url.path)
            #expect(throws: GitSyncRecoveryError.self, "\(path) \(bytes.count)") {
                try GitSyncFile.verifyAndAddOwnerWrite(path: url.path, root: fixture.root.path)
            }
            #expect(fixture.mode(url) == 0o444)
        }
    }

    @Test func acceptsANewerCommitGraphAfterAConfirmedDownload() throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        try fixture.git(["init", "--quiet", "--template="])
        try fixture.commit("one")
        try fixture.git(["commit-graph", "write", "--reachable"])
        let url = fixture.root.appendingPathComponent(".git/objects/info/commit-graph")
        let record = try GitSyncFile.verifyAndAddOwnerWrite(path: url.path, root: fixture.root.path)
        let older = try Data(contentsOf: url)
        try fixture.commit("two")
        try fixture.git(["commit-graph", "write", "--reachable"])
        let newer = try Data(contentsOf: url)
        #expect(newer != older)
        // Synology's replacement arrives with ordinary permissions.
        _ = try fixture.replace(url, with: newer, mode: 0o644)
        try fixture.restore(record, confirmedDownload: true)
        #expect(fixture.mode(url) == 0o444)
        #expect(try Data(contentsOf: url) == newer)
    }

    @Test func rejectsMalformedOrMisnamedPackSidecars() throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let packID = Data(repeating: 0x1a, count: 20)
        let packName = String(repeating: "1a", count: 20)
        let header = Data("RIDX".utf8) + Data([0, 0, 0, 1, 0, 0, 0, 1])
        var index = Data([0xff, 0x74, 0x4f, 0x63, 0, 0, 0, 2]) + Data(repeating: 0, count: 1024)
        index[index.count - 1] = 1 // Fan-out declares one object but the object tables are absent.
        for (ext, body) in [("rev", header), ("rev", header + Data(repeating: 0, count: 20)),
                            ("rev", header + Data([1]) + packID), ("idx", index + packID)] {
            let url = try fixture.packFile(extension: ext, body: body + Data(Insecure.SHA1.hash(data: body)),
                                           nameDigest: packName)
            #expect(throws: GitSyncRecoveryError.self) {
                try GitSyncFile.verifyAndAddOwnerWrite(path: url.path, root: fixture.root.path)
            }
            #expect(fixture.mode(url) == 0o444)
            try FileManager.default.removeItem(at: url)
        }
    }

    @Test func inflatesAcrossInputAndOutputBoundaries() throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        try fixture.git(["init", "--quiet", "--template=", "--object-format=sha1"])
        // The 11-byte header puts the first raw object at exactly one output buffer.
        for size in [65_525, 65_526, 3 * 65_536] {
            let raw = Data("blob \(size)\0".utf8) + Data(repeating: 0xe5, count: size)
            let url = fixture.objectPath(raw: raw)
            let padded = try fixture.compressedWithEmptyBlocks(raw, count: 13_108)
            try padded.write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: url.path)
            let oid = url.deletingLastPathComponent().lastPathComponent + url.lastPathComponent
            #expect(try fixture.git(["cat-file", "-s", oid]) == String(size))
            let verified = try GitSyncFile.verifyAndAddOwnerWrite(path: url.path, root: fixture.root.path)
            try fixture.restore(verified, confirmedDownload: true)
            #expect(try Data(contentsOf: url) == padded)
        }
    }

    @Test func rejectsIncompleteAndOverlongLooseStreamsAndNoncanonicalSizes() throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let raw = Data("blob 1\0x".utf8)
        let compressed = try zlibCompress(raw)
        let url = fixture.objectPath(raw: raw)
        for bytes in [Data(compressed.dropLast()), compressed + Data([0]), compressed + compressed] {
            try bytes.write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: url.path)
            #expect(throws: GitSyncRecoveryError.self) {
                try GitSyncFile.verifyAndAddOwnerWrite(path: url.path, root: fixture.root.path)
            }
            #expect(fixture.mode(url) == 0o444)
            try FileManager.default.removeItem(at: url)
        }
        let malformed = try fixture.writeObject(raw: Data("blob 01\0x".utf8))
        #expect(throws: GitSyncRecoveryError.self) {
            try GitSyncFile.verifyAndAddOwnerWrite(path: malformed.path, root: fixture.root.path)
        }
        #expect(fixture.mode(malformed) == 0o444)
    }

    @Test(arguments: [false, true])
    func restoresAnEditedOriginalInode(confirmedDownload: Bool) throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let url = try fixture.writeObject(raw: Data("blob 5\0hello".utf8))
        let record = try GitSyncFile.verifyAndAddOwnerWrite(path: url.path, root: fixture.root.path)
        let edited = try zlibCompress(Data("blob 5\0jello".utf8))
        try fixture.overwriteInPlace(url, with: edited)
        let wrongObject = GitSyncRecoveryError.invalidGitFile("the object name does not match its contents")
        if confirmedDownload {
            #expect(throws: wrongObject) { try fixture.restore(record, confirmedDownload: true) }
        } else {
            try fixture.restore(record, confirmedDownload: false)
        }
        #expect(fixture.mode(url) == 0o444)
        #expect(try Data(contentsOf: url) == edited)
        #expect(throws: wrongObject) { try fixture.restore(record, confirmedDownload: true) }
    }

    @Test(arguments: [UInt16(0o444), UInt16(0o644)])
    func acceptsVerifiedReplacementOnlyAfterConfirmation(mode: UInt16) throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let raw = Data("blob 5\0hello".utf8)
        let url = try fixture.writeObject(raw: raw)
        let record = try GitSyncFile.verifyAndAddOwnerWrite(path: url.path, root: fixture.root.path)
        let encoded = try fixture.compressedWithEmptyBlocks(raw, count: 1)
        let moved = try fixture.replace(url, with: encoded, mode: mode)
        #expect(throws: GitSyncRecoveryError.restorationRefused("The path now refers to a different file.")) {
            try fixture.restore(record, confirmedDownload: false)
        }
        #expect(fixture.mode(url) == mode)
        try fixture.restore(record, confirmedDownload: true)
        #expect(fixture.mode(url) == 0o444)
        #expect(try Data(contentsOf: url) == encoded)
        #expect(fixture.mode(moved) == 0o644)
    }

    @Test(arguments: [UInt16(0o444), UInt16(0o644)])
    func rejectsUnrelatedReplacementEvenAfterConfirmation(mode: UInt16) throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let url = try fixture.writeObject(raw: Data("blob 5\0hello".utf8))
        let record = try GitSyncFile.verifyAndAddOwnerWrite(path: url.path, root: fixture.root.path)
        let unrelated = try zlibCompress(Data("blob 5\0jello".utf8))
        _ = try fixture.replace(url, with: unrelated, mode: mode)
        #expect(throws: GitSyncRecoveryError.invalidGitFile("the object name does not match its contents")) {
            try fixture.restore(record, confirmedDownload: true)
        }
        #expect(fixture.mode(url) == mode)
        #expect(try Data(contentsOf: url) == unrelated)
    }

    @Test func validatesRecordedModesAndDeviceAndPreservesIndependentModes() throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let url = try fixture.writeObject(raw: Data("blob 1\0x".utf8))
        let record = try GitSyncFile.verifyAndAddOwnerWrite(path: url.path, root: fixture.root.path)
        for pair: (UInt16, UInt16) in [(0o666, 0o644), (0o444, 0o444), (0o444, 0o600)] {
            #expect(throws: GitSyncRecoveryError.self) {
                try GitSyncFile.restore(path: url.path, root: fixture.root.path, originalMode: pair.0,
                                        temporaryMode: pair.1, inode: record.inode, device: record.device,
                                        confirmedDownload: true)
            }
        }
        #expect(throws: GitSyncRecoveryError.self) {
            try GitSyncFile.restore(path: url.path, root: fixture.root.path, originalMode: 0o444, temporaryMode: 0o644,
                                    inode: record.inode, device: record.device ^ 1, confirmedDownload: false)
        }
        #expect(fixture.mode(url) == 0o644)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        for confirmed in [false, true] {
            #expect(throws: GitSyncRecoveryError.self) { try fixture.restore(record, confirmedDownload: confirmed) }
            #expect(fixture.mode(url) == 0o600)
        }
    }

    @Test func checksTheDirectoryEntryAfterTheJournalCallback() throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let url = try fixture.writeObject(raw: Data("blob 5\0hello".utf8))
        let bytes = try Data(contentsOf: url)
        var moved: URL?
        #expect(throws: GitSyncRecoveryError.self) {
            try GitSyncFile.verifyAndAddOwnerWrite(path: url.path, root: fixture.root.path) { _ in
                moved = try fixture.replace(url, with: bytes, mode: 0o444)
            }
        }
        #expect(fixture.mode(try #require(moved)) == 0o444)
        #expect(fixture.mode(url) == 0o444)
    }

    @Test func rechecksModeLinkCountAndContentsAfterJournaling() throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let url = try fixture.writeObject(raw: Data("blob 5\0hello".utf8))
        #expect(throws: GitSyncRecoveryError.self) {
            try GitSyncFile.verifyAndAddOwnerWrite(path: url.path, root: fixture.root.path) { _ in
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            }
        }
        #expect(fixture.mode(url) == 0o600)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: url.path)
        let link = fixture.root.appendingPathComponent("hardlink")
        #expect(throws: GitSyncRecoveryError.self) {
            try GitSyncFile.verifyAndAddOwnerWrite(path: url.path, root: fixture.root.path) { _ in
                try FileManager.default.linkItem(at: url, to: link)
            }
        }
        #expect(fixture.mode(link) == 0o444)
        try FileManager.default.removeItem(at: link)
        let edited = try zlibCompress(Data("blob 5\0jello".utf8))
        #expect(throws: GitSyncRecoveryError.self) {
            try GitSyncFile.verifyAndAddOwnerWrite(path: url.path, root: fixture.root.path) { _ in
                try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
                try fixture.overwriteInPlace(url, with: edited)
                try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: url.path)
            }
        }
        #expect(fixture.mode(url) == 0o444)
        #expect(try Data(contentsOf: url) == edited)
    }

    @Test func restoresOnlyTheTemporaryMode() throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let url = try fixture.writeObject(raw: Data("tree 0\0".utf8))
        let verified = try GitSyncFile.verifyAndAddOwnerWrite(path: url.path, root: fixture.root.path)
        #expect(verified.originalMode == 0o444)
        #expect(verified.temporaryMode == 0o644)
        #expect(fixture.mode(url) == 0o644)
        try GitSyncFile.restore(path: url.path, root: fixture.root.path,
                                originalMode: verified.originalMode, temporaryMode: verified.temporaryMode)
        #expect(fixture.mode(url) == 0o444)

        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        #expect(throws: GitSyncRecoveryError.self) {
            try GitSyncFile.restore(path: url.path, root: fixture.root.path,
                                    originalMode: verified.originalMode, temporaryMode: verified.temporaryMode)
        }
        #expect(fixture.mode(url) == 0o600)
    }

    @Test func rejectsLinksTraversalAndNonGitPaths() throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let real = try fixture.writeObject(raw: Data("blob 1\0x".utf8))
        let record = try GitSyncFile.verifyAndAddOwnerWrite(path: real.path, root: fixture.root.path)
        let target = fixture.root.appendingPathComponent("saved-object")
        try FileManager.default.moveItem(at: real, to: target)
        try FileManager.default.createSymbolicLink(at: real, withDestinationURL: target)
        #expect(throws: GitSyncRecoveryError.unsafePath(real.path)) {
            try fixture.restore(record, confirmedDownload: true)
        }
        #expect(fixture.mode(target) == 0o644)

        try FileManager.default.removeItem(at: real)
        try FileManager.default.moveItem(at: target, to: real)
        try fixture.restore(record, confirmedDownload: false)
        let fanout = real.deletingLastPathComponent()
        let saved = fixture.root.appendingPathComponent("saved-fanout", isDirectory: true)
        try FileManager.default.moveItem(at: fanout, to: saved)
        try FileManager.default.createSymbolicLink(at: fanout, withDestinationURL: saved)
        #expect(throws: GitSyncRecoveryError.unsafePath(real.path)) {
            try GitSyncFile.verifyAndAddOwnerWrite(path: real.path, root: fixture.root.path)
        }
        #expect(fixture.mode(saved.appendingPathComponent(real.lastPathComponent)) == 0o444)

        let traversal = fixture.root.path + "/nested/.." + real.path.dropFirst(fixture.root.path.count)
        #expect(throws: GitSyncRecoveryError.unsafePath(traversal)) {
            try GitSyncFile.verifyAndAddOwnerWrite(path: traversal, root: fixture.root.path)
        }
        #expect(throws: GitSyncRecoveryError.unsafePath(real.path)) {
            try GitSyncFile.verifyAndAddOwnerWrite(path: real.path, root: fixture.root.appendingPathComponent("other").path)
        }
        #expect(GitSyncFile.kind(for: fixture.root.appendingPathComponent(".github/objects/aa/file").path) == nil)
        #expect(GitSyncFile.kind(for: fixture.root.appendingPathComponent(".git/objects/pack/pack-xyz.pack").path) == nil)
        #expect(GitSyncFile.kind(for: real.path + "/") == nil)
    }

    @Test func restorationRejectsHardLinksAndNonRegularEntries() throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let url = try fixture.writeObject(raw: Data("blob 1\0x".utf8))
        let record = try GitSyncFile.verifyAndAddOwnerWrite(path: url.path, root: fixture.root.path)
        let alias = fixture.root.appendingPathComponent("hardlink")
        try FileManager.default.linkItem(at: url, to: alias)
        for confirmed in [false, true] {
            #expect(throws: GitSyncRecoveryError.self) { try fixture.restore(record, confirmedDownload: confirmed) }
        }
        #expect(fixture.mode(alias) == 0o644)
        try FileManager.default.removeItem(at: url)
        try #require(mkfifo(url.path, 0o644) == 0)
        #expect(throws: GitSyncRecoveryError.notRegularFile) { try fixture.restore(record, confirmedDownload: true) }
        #expect(fixture.mode(alias) == 0o644)
    }
}

@Suite struct GitSyncLogParserTests {
    @Test func parsesPermissionAndCompletionLines() throws {
        let failure = "2026-12-08T22:29:00 ( 1021:91520) [ERROR] download-remote-handler.cpp(393): Worker (284629): Unable to handle locked/no permission file '/Volumes/1TB/Code/Apps/Minutes/.git/objects/05/38b769aeaddada007bc2e7116fa0cff14b5a34'."
        guard case .permissionFailure(let path, let thread, let timestamp)? = GitSyncLogParser.parse(failure) else {
            Issue.record("Expected permission failure")
            return
        }
        #expect(path == "/Volumes/1TB/Code/Apps/Minutes/.git/objects/05/38b769aeaddada007bc2e7116fa0cff14b5a34")
        #expect(thread == "91520")
        #expect(timestamp != nil)

        let download = "2026-12-08T21:56:56 ( 1021:91520) [INFO] download-remote-handler.cpp(216): Session (7): Path '/Apps/Minutes/.git/objects/6a/a590cda4b133e4dd431610df5889a407af2c62' is ACL permitted to access, download it"
        guard case .downloadPath(let relative, let downloadThread, _)? = GitSyncLogParser.parse(download) else {
            Issue.record("Expected download path")
            return
        }
        #expect(relative == "/Apps/Minutes/.git/objects/6a/a590cda4b133e4dd431610df5889a407af2c62")
        #expect(downloadThread == "91520")

        let success = "2026-12-08T21:56:56 ( 1021:91520) [INFO] error-handler.cpp(79): Handle error: (0) Successful."
        guard case .successful(let successThread, _)? = GitSyncLogParser.parse(success) else {
            Issue.record("Expected success")
            return
        }
        #expect(successThread == "91520")

        let done = "2026-12-08T21:56:56 ( 1021:91520) [INFO] event-manager.cpp(302): DoneEvent: Event<FileAddEvent>[7]{source: server, type: file, file_id: '1', parent_id: '2', path: '/Apps/Minutes/.git/objects/6a/a590cda4b133e4dd431610df5889a407af2c62', sync_id: 12023238, max_id: 12023238}"
        guard case .completed(let donePath, _)? = GitSyncLogParser.parse(done) else {
            Issue.record("Expected done event")
            return
        }
        #expect(donePath == "/Apps/Minutes/.git/objects/6a/a590cda4b133e4dd431610df5889a407af2c62")
        #expect(GitSyncLogParser.parse("not a daemon log line") == nil)
    }

    @Test(arguments: ["( 1021:91520)", "( 1021: 3744)", "(51021: 3744)", "(51021:91520)"])
    func readsProcessAndThreadIDsWithAndWithoutPadding(ids: String) {
        let line = "2026-12-08T21:56:56 \(ids) [INFO] error-handler.cpp(79): Handle error: (0) Successful."
        guard case .successful(let thread, _)? = GitSyncLogParser.parse(line) else {
            Issue.record("Expected success")
            return
        }
        #expect(thread == (ids.contains("3744") ? "3744" : "91520"))
    }
}

@Suite struct GitSyncRecoveryJournalTests {
    @Test func settingsFromVersion12KeepRecursiveCoverage() throws {
        let json = Data(#"{"isEnabled":true,"roots":["/Code"]}"#.utf8)
        let settings = try JSONDecoder().decode(GitSyncRecoverySettings.self, from: json)
        #expect(settings.isEnabled)
        #expect(settings.repositories.isEmpty)
        #expect(settings.coversRepository("/Code"))
        #expect(settings.coversRepository("/Code/projects/future"))
        #expect(!settings.coversRepository("/Code-copy/project"))
    }

    @Test func keepsSettingsAndRecordsOutsideTheRepairJournalFolder() throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let root = fixture.root.appendingPathComponent("GitRecovery", isDirectory: true)
        let journal = try GitSyncRecoveryJournal(root: root)
        try journal.saveSettings(GitSyncRecoverySettings(isEnabled: true, roots: [fixture.root.path]))
        let record = GitSyncRecoveryRecord(path: fixture.root.appendingPathComponent(".git/objects/aa/x").path,
                                           root: fixture.root.path, originalMode: 0o444, temporaryMode: 0o644,
                                           inode: 1, device: 2, startedAt: Date(timeIntervalSince1970: 10),
                                           state: .restored)
        try journal.saveRecords([record])
        let loaded = try journal.load()
        #expect(loaded.settings.isEnabled)
        #expect(loaded.settings.roots == [fixture.root.path])
        #expect(loaded.records == [record])
    }
}

@Suite struct GitSyncRecoveryServiceTests {
    @Test func folderBatchIsOrderIndependentAndPreservesEarlierSelections() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let journal = try GitSyncRecoveryJournal(root: fixture.root.appendingPathComponent("Settings"))
        let service = GitSyncRecoveryService(journal: journal)
        let code = fixture.root.appendingPathComponent("Code")
        let nested = code.appendingPathComponent("Nested")
        let sibling = fixture.root.appendingPathComponent("Code-archive")
        for url in [nested, sibling] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        let batch = try await service.addFolders([nested, sibling, code, nested])
        #expect(batch.added == [code.path, sibling.path].sorted())
        #expect(batch.covered == [nested.path: code.path])
        #expect(try journal.loadSettings().roots == batch.added)
        let repeated = try await service.addFolders([code, nested])
        #expect(repeated.added.isEmpty)
        #expect(repeated.covered == [code.path: code.path, nested.path: code.path])
        try await service.addRoot(fixture.root)
        try await service.removeRoot(fixture.root.path)
        #expect(try journal.loadSettings().roots == batch.added)
    }

    @Test func invalidSelectionLeavesWholeBatchUnsaved() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let journal = try GitSyncRecoveryJournal(root: fixture.root.appendingPathComponent("Settings"))
        let service = GitSyncRecoveryService(journal: journal)
        let repo = fixture.root.appendingPathComponent("A")
        try fixture.git(["init", "-q", repo.path])
        let plain = fixture.root.appendingPathComponent("Z")
        try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)
        let missing = plain.appendingPathComponent("missing")
        await #expect(throws: (any Error).self) {
            _ = try await service.addFolders([repo, missing])
        }
        await #expect(throws: (any Error).self) {
            _ = try await service.addFolders([repo, plain], repositoriesOnly: true)
        }
        #expect(try journal.loadSettings() == .disabled)
        #expect(await service.snapshot().settings == .disabled)
    }

    @Test func selectingARepositoryKeepsNestedRepositoriesIndependent() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let journal = try GitSyncRecoveryJournal(root: fixture.root.appendingPathComponent("Settings"))
        let service = GitSyncRecoveryService(journal: journal)
        let outer = fixture.root.appendingPathComponent("Outer")
        let inner = outer.appendingPathComponent("Nested")
        try fixture.git(["init", "-q", outer.path])
        _ = try await service.addFolders([outer], repositoriesOnly: true)
        try fixture.git(["init", "-q", inner.path])
        var settings = try journal.loadSettings()
        #expect(settings.roots.isEmpty)
        #expect(settings.coversRepository(outer.path))
        #expect(!settings.coversRepository(inner.path))
        #expect(try await service.addFolders([outer], repositoriesOnly: true).covered == [outer.path: outer.path])
        _ = try await service.addFolders([inner], repositoriesOnly: true)
        try await service.removeRepository(outer.path)
        settings = await GitSyncRecoveryService(journal: journal).snapshot().settings
        #expect(settings.repositories == [inner.path])
        #expect(!settings.coversRepository(outer.path))
    }

    @Test func failedBatchSaveCanBeRetriedWithoutPartialCoverage() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let journal = try GitSyncRecoveryJournal(root: fixture.root.appendingPathComponent("Settings"))
        let service = GitSyncRecoveryService(journal: journal)
        let directories = ["Apps", "Sites"].map { fixture.root.appendingPathComponent($0) }
        for url in directories {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        let settingsFile = journal.root.appendingPathComponent("Settings.json")
        try FileManager.default.createDirectory(at: settingsFile, withIntermediateDirectories: false)
        await #expect(throws: (any Error).self) { _ = try await service.addFolders(directories) }
        #expect(await service.snapshot().settings == .disabled)
        try FileManager.default.removeItem(at: settingsFile)
        let retried = try await service.addFolders(directories)
        #expect(retried.added == directories.map(\.path))
        #expect(try journal.loadSettings().roots == retried.added)
    }

    @Test func exactSelectionRepairsOnlyItsOwnStoreAndRemovalRestoresTheFile() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let (service, _, log) = try makeService(fixture: fixture, clock: Clock())
        try await service.removeRoot(fixture.root.path)
        try fixture.git(["init", "-q"])
        let object = try fixture.writeObject(raw: Data("blob 5\0hello".utf8))
        let relative = String(object.path.dropFirst(fixture.root.path.count))
        let nested = fixture.root.appendingPathComponent("Nested")
        try fixture.git(["init", "-q", nested.path])
        let nestedObject = URL(fileURLWithPath: nested.path + relative)
        try FileManager.default.createDirectory(at: nestedObject.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: object, to: nestedObject)
        _ = try await service.addFolders([fixture.root], repositoriesOnly: true)
        await service.tickForTesting()
        for _ in 0..<2 {
            try append(event("PullEvent", "/Nested" + relative), to: log)
            try append(errorLine(path: nestedObject.path), to: log)
        }
        await service.tickForTesting()
        #expect(fixture.mode(nestedObject) == 0o444)
        #expect(await service.snapshot().records.isEmpty)
        for _ in 0..<2 {
            try append(event("PullEvent", relative), to: log)
            try append(errorLine(path: object.path), to: log)
        }
        await service.tickForTesting()
        #expect(fixture.mode(object) == 0o644)
        try await service.removeRepository(fixture.root.path)
        #expect(fixture.mode(object) == 0o444)
        #expect(await service.snapshot().activePaths.isEmpty)
    }

    private func makeService(fixture: GitFixture, clock: Clock, timeout: TimeInterval = 120)
        throws -> (GitSyncRecoveryService, GitSyncRecoveryJournal, URL) {
        let log = fixture.root.appendingPathComponent("daemon.log")
        try Data().write(to: log)
        let journal = try GitSyncRecoveryJournal(root: fixture.root.appendingPathComponent("Journal"))
        try journal.saveSettings(GitSyncRecoverySettings(isEnabled: true, roots: [fixture.root.path]))
        let service = GitSyncRecoveryService(journal: journal, logURL: log, now: { clock.date },
                                             completionTimeout: timeout, requiredFailures: 2, failureWindow: 60)
        return (service, journal, log)
    }

    private func append(_ text: String, to url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((text + "\n").utf8))
    }

    private func errorLine(path: String) -> String {
        "2026-12-08T22:29:00 ( 1021:100) [ERROR] download-remote-handler.cpp(393): Worker (1): Unable to handle locked/no permission file '\(path)'."
    }

    // Mirrors the session and event order recorded by the M6. The daemon may retry the
    // same server event on a different worker.
    private func event(_ action: String, _ relative: String, session: Int = 7,
                       id: Int = 12050096, kind: String = "FileAddEvent") -> String {
        "2026-12-08T22:29:00 ( 1021:100) [INFO] event-manager.cpp(302): \(action): Event<\(kind)>[\(session)]{source: server, type: file, file_id: '1', parent_id: '2', path: '\(relative)', sync_id: \(id), max_id: \(id)}"
    }

    @Test func oldFailuresAndCompletedDownloadsDoNotOpenARepair() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let clock = Clock()
        let (service, _, log) = try makeService(fixture: fixture, clock: clock)
        let object = try fixture.writeObject(raw: Data("blob 5\0hello".utf8))
        let relative = String(object.path.dropFirst(fixture.root.path.count))
        let attempt = [event("PullEvent", relative), errorLine(path: object.path)]
        await service.tickForTesting()
        for line in attempt + attempt { try append(line.replacingOccurrences(of: "22:29:", with: "10:29:"), to: log) }
        await service.tickForTesting()
        #expect(fixture.mode(object) == 0o444)
        for line in attempt + attempt + [event("DoneEvent", relative)] { try append(line, to: log) }
        await service.tickForTesting()
        #expect(fixture.mode(object) == 0o444)
        #expect(await service.snapshot().records.isEmpty)
    }

    @Test func onlyThePendingServerEventCanCompleteTheRepair() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let clock = Clock()
        let (service, _, log) = try makeService(fixture: fixture, clock: clock)
        let object = try fixture.writeObject(raw: Data("tree 0\0".utf8))
        let relative = String(object.path.dropFirst(fixture.root.path.count))
        await service.tickForTesting()
        for _ in 0..<2 {
            try append(event("PullEvent", relative), to: log)
            try append(errorLine(path: object.path), to: log)
        }
        await service.tickForTesting()
        #expect(fixture.mode(object) == 0o644)
        for unrelated in [event("DoneEvent", relative, session: 8), event("DoneEvent", relative, id: 999),
                          event("DoneEvent", relative, kind: "FileRemoveEvent")] {
            try append(unrelated, to: log)
            await service.tickForTesting()
            #expect(fixture.mode(object) == 0o644)
        }
        try append(event("DoneEvent", relative), to: log)
        await service.tickForTesting()
        #expect(fixture.mode(object) == 0o444)
        #expect(await service.snapshot().records.first?.state == .restored)
    }

    @Test func completionLoggedByAPaddedThreadIDEndsTheRepair() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let (service, _, log) = try makeService(fixture: fixture, clock: Clock())
        let object = try fixture.writeObject(raw: Data("tree 0\0".utf8))
        let relative = String(object.path.dropFirst(fixture.root.path.count))
        await service.tickForTesting()
        for _ in 0..<2 {
            try append(event("PullEvent", relative), to: log)
            try append(errorLine(path: object.path), to: log)
        }
        await service.tickForTesting()
        #expect(fixture.mode(object) == 0o644)
        try append(event("DoneEvent", relative).replacingOccurrences(of: "( 1021:100)", with: "( 1021: 3744)"), to: log)
        await service.tickForTesting()
        #expect(fixture.mode(object) == 0o444)
        #expect(await service.snapshot().records.first?.state == .restored)
    }

    @Test func aSelectedRepositoryCoversItsSubmodulesButNotNestedRepositories() throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        for repository in ["library", "app", "app/nested"] {
            try fixture.git(["init", "-q", repository])
            try fixture.commit("one", in: repository)
        }
        try fixture.git(["-C", "app", "-c", "protocol.file.allow=always", "submodule", "--quiet", "add",
                         fixture.root.path + "/library", "vendor/objects"])
        try fixture.commit("two", in: "app/vendor/objects")
        let app = fixture.root.appendingPathComponent("app").path
        let settings = GitSyncRecoverySettings(isEnabled: true, repositories: [app])
        let submodule = try fixture.readOnlyFiles(in: "app/.git/modules/vendor/objects/objects")
        #expect(!submodule.isEmpty)
        for url in submodule {
            #expect(GitSyncFile.kind(for: url.path) == .looseObject)
            #expect(settings.root(forGitFile: url.path) == app)
        }
        for url in try fixture.readOnlyFiles(in: "app/nested/.git/objects") {
            #expect(settings.root(forGitFile: url.path) == nil)
        }
    }

    @Test func repeatedErrorGrantsTemporaryWriteAndSuccessRestoresIt() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let clock = Clock()
        let (service, _, log) = try makeService(fixture: fixture, clock: clock)
        let object = try fixture.writeObject(raw: Data("blob 5\0hello".utf8))
        // The daemon log reports completion relative to the Synology sync root.
        let relativePath = "/" + object.path.dropFirst(fixture.root.path.count + 1)

        await service.tickForTesting() // open the tail at its current end
        let failureContext = "2026-12-08T22:29:00 ( 1021:100) [INFO] download-remote-handler.cpp(216): Session (7): Path '\(relativePath)' is ACL permitted to access, download it"
        for _ in 0..<2 {
            try append(failureContext, to: log)
            try append(errorLine(path: object.path), to: log)
        }
        await service.tickForTesting()
        #expect(fixture.mode(object) == 0o644)
        var snapshot = await service.snapshot()
        #expect(snapshot.activePaths == [object.path])
        #expect(snapshot.records.first?.state == .awaitingSynology)

        let thread = "200"
        let download = "2026-12-08T22:29:02 ( 1021:\(thread)) [INFO] download-remote-handler.cpp(216): Session (7): Path '\(relativePath)' is ACL permitted to access, download it"
        let success = "2026-12-08T22:29:02 ( 1021:\(thread)) [INFO] error-handler.cpp(79): Handle error: (0) Successful."
        try append(download, to: log)
        try append(success, to: log)
        await service.tickForTesting()
        #expect(fixture.mode(object) == 0o444)
        snapshot = await service.snapshot()
        #expect(snapshot.activePaths.isEmpty)
        #expect(snapshot.records.first?.state == .restored)
        #expect(snapshot.lastError == nil)
    }

    @Test func timeoutRestoresTheOriginalMode() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let clock = Clock()
        let (service, _, log) = try makeService(fixture: fixture, clock: clock, timeout: 5)
        let object = try fixture.writeObject(raw: Data("blob 5\0hello".utf8))
        await service.tickForTesting()
        let relative = String(object.path.dropFirst(fixture.root.path.count))
        for _ in 0..<2 {
            try append(event("PullEvent", relative), to: log)
            try append(errorLine(path: object.path), to: log)
        }
        await service.tickForTesting()
        #expect(fixture.mode(object) == 0o644)
        clock.date = clock.date.addingTimeInterval(10)
        await service.tickForTesting()
        #expect(fixture.mode(object) == 0o444)
        let snapshot = await service.snapshot()
        #expect(snapshot.records.first?.state == .failed)
        #expect(snapshot.records.first?.message?.contains("did not confirm") == true)
    }

    @Test(arguments: ["disable", "remove", "quit"])
    func stoppingRecoveryRestoresActivePermissions(_ action: String) async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let (service, _, log) = try makeService(fixture: fixture, clock: Clock())
        let object = try fixture.writeObject(raw: Data("tree 0\0".utf8))
        let relative = String(object.path.dropFirst(fixture.root.path.count))
        await service.tickForTesting()
        for _ in 0..<2 {
            try append(event("PullEvent", relative), to: log)
            try append(errorLine(path: object.path), to: log)
        }
        await service.tickForTesting()
        #expect(fixture.mode(object) == 0o644)
        switch action {
        case "disable": try await service.setEnabled(false)
        case "remove": try await service.removeRoot(fixture.root.path)
        default: await service.shutdown()
        }
        #expect(fixture.mode(object) == 0o444)
        #expect(await service.snapshot().activePaths.isEmpty)
        #expect(await service.snapshot().restoredCount == 0)
    }

    @Test func failedSettingsSaveStillRevokesAnActiveGrant() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let (service, journal, log) = try makeService(fixture: fixture, clock: Clock())
        let object = try fixture.writeObject(raw: Data("tree 0\0".utf8))
        let relative = String(object.path.dropFirst(fixture.root.path.count))
        await service.tickForTesting()
        for _ in 0..<2 {
            try append(event("PullEvent", relative), to: log)
            try append(errorLine(path: object.path), to: log)
        }
        await service.tickForTesting()
        #expect(fixture.mode(object) == 0o644)
        let settings = journal.root.appendingPathComponent("Settings.json")
        try FileManager.default.removeItem(at: settings)
        try FileManager.default.createDirectory(at: settings, withIntermediateDirectories: false)
        await #expect(throws: Error.self) { try await service.setEnabled(false) }
        #expect(await service.snapshot().activePaths.isEmpty)
        #expect(fixture.mode(object) == 0o444)
    }

    @Test func reconnectingTheVolumeRestoresInterruptedWorkWithRecoveryOff() async throws {
        let volume = try GitFixture(), app = try GitFixture()
        defer { volume.cleanup(); app.cleanup() }
        let clock = Clock()
        let object = try volume.writeObject(raw: Data("blob 5\0hello".utf8))
        let verified = try GitSyncFile.verifyAndAddOwnerWrite(path: object.path, root: volume.root.path)
        let journal = try GitSyncRecoveryJournal(root: app.root.appendingPathComponent("GitRecovery"))
        try journal.saveRecords([GitSyncRecoveryRecord(path: object.path, root: volume.root.path,
            originalMode: verified.originalMode, temporaryMode: verified.temporaryMode,
            inode: verified.inode, device: verified.device, startedAt: clock.date, state: .awaitingSynology)])
        let service = GitSyncRecoveryService(journal: journal, logURL: app.root.appendingPathComponent("daemon.log"),
                                             now: { clock.date })
        let offline = app.root.appendingPathComponent("offline")
        try FileManager.default.moveItem(at: volume.root, to: offline)
        await service.recoverForTesting()
        try FileManager.default.moveItem(at: offline, to: volume.root)
        clock.date = clock.date.addingTimeInterval(61)
        await service.tickForTesting()
        #expect(volume.mode(object) == 0o444)
        #expect(await service.snapshot().restoredCount == 0)
    }

    @Test func launchRecoversAnInterruptedPermissionChange() async throws {
        let fixture = try GitFixture()
        defer { fixture.cleanup() }
        let clock = Clock()
        let object = try fixture.writeObject(raw: Data("blob 5\0hello".utf8))
        let verified = try GitSyncFile.verifyAndAddOwnerWrite(path: object.path, root: fixture.root.path)
        let journal = try GitSyncRecoveryJournal(root: fixture.root.appendingPathComponent("Journal"))
        try journal.saveSettings(GitSyncRecoverySettings(isEnabled: true, roots: [fixture.root.path]))
        let record = GitSyncRecoveryRecord(path: object.path, root: fixture.root.path,
                                           originalMode: 0o444, temporaryMode: 0o644,
                                           inode: verified.inode, device: verified.device, startedAt: clock.date,
                                           state: .awaitingSynology)
        try journal.saveRecords([record])
        let service = GitSyncRecoveryService(journal: journal,
                                             logURL: fixture.root.appendingPathComponent("missing.log"),
                                             now: { clock.date })
        await service.recoverForTesting()
        #expect(fixture.mode(object) == 0o444)
        let snapshot = await service.snapshot()
        #expect(snapshot.records.first?.state == .failed)
        #expect(snapshot.restoredCount == 0)
    }
}
