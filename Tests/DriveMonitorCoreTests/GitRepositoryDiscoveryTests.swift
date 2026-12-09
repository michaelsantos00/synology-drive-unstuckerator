import Darwin
import Foundation
import Testing
@testable import DriveMonitorCore

@Suite struct GitRepositoryDiscoveryTests {
    private let fm = FileManager.default

    private func temporaryDirectory() throws -> URL {
        let url = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    @discardableResult
    private func makeRepository(_ directory: URL) throws -> URL {
        try fm.createDirectory(at: directory.appendingPathComponent(".git/objects"), withIntermediateDirectories: true)
        try Data("ref: refs/heads/main\n".utf8).write(to: directory.appendingPathComponent(".git/HEAD"))
        return directory
    }

    private func makeAlias(to target: URL, at alias: URL) throws {
        let data = try target.bookmarkData(options: .suitableForBookmarkFile)
        try URL.writeBookmarkData(data, to: alias)
        #expect(try alias.resourceValues(forKeys: [.isAliasFileKey]).isAliasFile == true)
    }

    @Test func findsRootAndNestedRepositoriesIncludingHiddenParentsInPathOrder() async throws {
        let root = try temporaryDirectory()
        defer { try? fm.removeItem(at: root) }
        let project = try makeRepository(root.appendingPathComponent("Team Projects/Zeta"))
        let hidden = try makeRepository(root.appendingPathComponent(".hidden/Another"))
        let nested = try makeRepository(project.appendingPathComponent("Vendor/Nested"))
        try makeRepository(root)
        try makeRepository(root.appendingPathComponent(".git/objects/decoy"))
        let pointer = root.appendingPathComponent("Worktree/.git")
        let insideWorktree = try makeRepository(pointer.deletingLastPathComponent().appendingPathComponent("Nested"))
        try Data("gitdir: \(project.path)/.git\n".utf8).write(to: pointer)
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: pointer.path)

        let result = try await GitRepositoryDiscovery.scan(in: root)
        #expect(result.repositories.map(\.path) == [root, hidden, project, nested, insideWorktree].map(\.path))
        #expect(result.gitFileCount == 1)
        #expect(result.inaccessibleCount == 0)
        for url in result.repositories { try GitRepositoryDiscovery.validateRepository(url) }
        #expect(throws: Error.self) { try GitRepositoryDiscovery.validateRepository(pointer.deletingLastPathComponent()) }
    }

    @Test func ignoresBareIncompleteAndNonregularGitMetadata() async throws {
        let root = try temporaryDirectory()
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root.appendingPathComponent("Bare.git/objects"), withIntermediateDirectories: true)
        try Data().write(to: root.appendingPathComponent("Bare.git/HEAD"))
        try fm.createDirectory(at: root.appendingPathComponent("MissingHEAD/.git/objects"), withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appendingPathComponent("FileObjects/.git"), withIntermediateDirectories: true)
        try Data().write(to: root.appendingPathComponent("FileObjects/.git/objects"))
        try Data().write(to: root.appendingPathComponent("FileObjects/.git/HEAD"))
        let fifo = root.appendingPathComponent("FIFO/.git/HEAD")
        try fm.createDirectory(at: root.appendingPathComponent("FIFO/.git/objects"), withIntermediateDirectories: true)
        try #require(mkfifo(fifo.path, 0o600) == 0)

        let result = try await GitRepositoryDiscovery.scan(in: root)
        #expect(result == GitRepositoryDiscoveryResult(repositories: [], inaccessibleCount: 0, gitFileCount: 0))
        #expect(throws: Error.self) { try GitRepositoryDiscovery.validateRepository(root) }
    }

    @Test func excludesDirectoryLinksFinderAliasesAndReplacedMetadata() async throws {
        let fixture = try temporaryDirectory()
        defer { try? fm.removeItem(at: fixture) }
        let outside = try makeRepository(fixture.appendingPathComponent("External"))
        let root = fixture.appendingPathComponent("Chosen")
        let checkout = try makeRepository(root.appendingPathComponent("Checkout"))
        let linkedFolder = root.appendingPathComponent("Directory link")
        try fm.createSymbolicLink(at: linkedFolder, withDestinationURL: outside)
        try fm.createSymbolicLink(at: root.appendingPathComponent("Cycle"), withDestinationURL: root)
        try makeAlias(to: outside, at: root.appendingPathComponent("Directory alias"))
        try fm.createSymbolicLink(at: root.appendingPathComponent(".git"),
                                  withDestinationURL: outside.appendingPathComponent(".git"))

        #expect(try await GitRepositoryDiscovery.scan(in: root).repositories.map(\.path) == [checkout.path])
        await #expect(throws: Error.self) { try await GitRepositoryDiscovery.scan(in: linkedFolder) }
        #expect(throws: Error.self) { try GitRepositoryDiscovery.validateRepository(linkedFolder) }
        let aliasOfRoot = fixture.appendingPathComponent("Alias of chosen")
        try fm.createSymbolicLink(at: aliasOfRoot, withDestinationURL: root)
        #expect(throws: Error.self) {
            try GitRepositoryDiscovery.validateRepository(aliasOfRoot.appendingPathComponent("Checkout"))
        }
        for component in ["objects", "HEAD"] {
            let entry = checkout.appendingPathComponent(".git/" + component)
            try fm.removeItem(at: entry)
            try fm.createSymbolicLink(at: entry, withDestinationURL: outside.appendingPathComponent(".git/" + component))
            #expect(throws: Error.self) { try GitRepositoryDiscovery.validateRepository(checkout) }
            #expect(try await GitRepositoryDiscovery.scan(in: root).repositories.isEmpty)
            try fm.removeItem(at: entry)
            try makeRepository(checkout)
        }
        let head = checkout.appendingPathComponent(".git/HEAD")
        try fm.removeItem(at: head)
        try makeAlias(to: outside.appendingPathComponent(".git/HEAD"), at: head)
        #expect(throws: Error.self) { try GitRepositoryDiscovery.validateRepository(checkout) }
    }

    @Test(.enabled(if: geteuid() != 0)) func countsInaccessiblePortionsAndKeepsScanningSiblings() async throws {
        let root = try temporaryDirectory()
        defer { try? fm.removeItem(at: root) }
        let visible = try makeRepository(root.appendingPathComponent("Visible"))
        let blocked = try makeRepository(root.appendingPathComponent("Blocked"))
        let unreadableGit = try makeRepository(root.appendingPathComponent("UnreadableGit"))
        let nested = try makeRepository(unreadableGit.appendingPathComponent("Nested"))
        let objects = visible.appendingPathComponent(".git/objects")
        let metadata = unreadableGit.appendingPathComponent(".git")
        for url in [blocked, metadata, objects] {
            try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
        }
        defer {
            for url in [blocked, metadata, objects] {
                try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
            }
        }
        let result = try await GitRepositoryDiscovery.scan(in: root)
        #expect(result.repositories.map(\.path) == [nested.path, visible.path])
        #expect(result.inaccessibleCount == 2)
        #expect(result.gitFileCount == 0)
        await #expect(throws: Error.self) { try await GitRepositoryDiscovery.scan(in: blocked) }
    }

    @Test func rejectsFilesystemRootAndScanningInsideGitMetadata() async throws {
        let root = try temporaryDirectory()
        defer { try? fm.removeItem(at: root) }
        let insideObjects = try makeRepository(root.appendingPathComponent(".git/objects/decoy"))
        for url in [URL(fileURLWithPath: "/"), root.appendingPathComponent(".git"), insideObjects] {
            await #expect(throws: Error.self) { try await GitRepositoryDiscovery.scan(in: url) }
            #expect(throws: Error.self) { try GitRepositoryDiscovery.validateRepository(url) }
        }
    }

    @MainActor
    @Test func propagatesCallerCancellation() async throws {
        let root = try temporaryDirectory()
        defer { try? fm.removeItem(at: root) }
        let scan = Task { try await GitRepositoryDiscovery.scan(in: root) }
        scan.cancel()
        await #expect(throws: CancellationError.self) { try await scan.value }
    }
}
