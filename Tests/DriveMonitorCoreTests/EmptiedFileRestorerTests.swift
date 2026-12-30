import Darwin
import Foundation
import Synchronization
import Testing
@testable import DriveMonitorCore

@Suite struct EmptiedFileRestorerTests {
    /// Everything a restore needs, with one emptied file in the synced folder.
    private struct Fixture {
        let drive: SynologyStandIn
        let store: EmptiedFileStore
        let restorer: EmptiedFileRestorer
        let url: URL
        let contents: String

        init(_ path: String = "Client/Reel.mov", contents: String = "footage worth keeping", remotePath: String = "/") throws {
            drive = try SynologyStandIn(remotePath: remotePath)
            store = try EmptiedFileStore(root: drive.support.appendingPathComponent("EmptiedFiles"))
            restorer = EmptiedFileRestorer(catalog: drive.catalog, store: store, system: drive.system)
            url = try drive.addEmptiedFile(path, contents)
            self.contents = contents
        }

        var path: String { String(url.path.dropFirst(drive.folder.path.count + 1)) }
        func file() throws -> EmptiedFile { try #require(try drive.emptied(path)) }
        func read() throws -> String { try String(contentsOf: url, encoding: .utf8) }
        var siblings: [String] { get throws { try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path).sorted() } }
        var workFolders: [String] { (try? FileManager.default.contentsOfDirectory(atPath: store.root.appendingPathComponent("Work").path)) ?? [] }

        /// The file is back under its own name, will stay, and nothing else is left anywhere.
        func expectRestored(sourceLocation: SourceLocation = #_sourceLocation) throws {
            #expect(try read() == contents, sourceLocation: sourceLocation)
            #expect(try siblings == [url.lastPathComponent], sourceLocation: sourceLocation)
            #expect(drive.survivesClearing(url), sourceLocation: sourceLocation)
            #expect(store.state.active == nil && workFolders.isEmpty, sourceLocation: sourceLocation)
        }

        /// The empty original is still there with its own record, and nothing else is left anywhere.
        func expectUntouched(_ file: EmptiedFile, sourceLocation: SourceLocation = #_sourceLocation) throws {
            #expect(try drive.emptied(path) == file, sourceLocation: sourceLocation)
            #expect(try siblings == [url.lastPathComponent], sourceLocation: sourceLocation)
            #expect(store.state.active == nil && workFolders.isEmpty, sourceLocation: sourceLocation)
        }
    }

    @Test func restoresFromTheMountedShare() async throws {
        let fixture = try Fixture(remotePath: "/Projects/"); defer { fixture.drive.remove() }
        let file = try fixture.file()
        let steps = Mutex<[EmptiedFileStep]>([])
        let outcome = try await fixture.restorer.restore(file) { step in steps.withLock { $0.append(step) } }
        #expect(outcome == .replaced(isConfirmed: true))
        try fixture.expectRestored()
        // Synology has it under its own name, as a new item with the same contents.
        let item = try #require(try fixture.drive.record(fixture.path))
        #expect(item.id != file.itemID && item.hash == file.hash && item.size == file.size)
        #expect(steps.withLock { $0 } == [.preparing, .copying(done: 0, total: 21), .copying(done: 21, total: 21), .uploading, .checking, .placing, .confirming])
        // The one file macOS was asked to clear is the new copy.
        #expect(fixture.drive.cleared.count == 1 && fixture.drive.cleared[0].contains(".__requeued-"))
    }

    @Test func keepsDatesPermissionsAndFinderTags() async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let created = Date(timeIntervalSince1970: 1_700_000_000), modified = fixture.drive.clock.addingTimeInterval(-86_400)
        #expect(chmod(fixture.url.path, 0o700) == 0)
        let tags = Array("tags".utf8)
        #expect(setxattr(fixture.url.path, "com.apple.metadata:_kMDItemUserTags", tags, tags.count, 0, 0) == 0)
        #expect(setxattr(fixture.url.path, "com.example.record-of-the-old-item", tags, tags.count, 0, 0) == 0)
        try FileManager.default.setAttributes([.creationDate: created], ofItemAtPath: fixture.url.path)
        _ = try await fixture.restorer.restore(try fixture.file())
        let attributes = try FileManager.default.attributesOfItem(atPath: fixture.url.path)
        #expect(attributes[.posixPermissions] as? Int == 0o700)
        #expect(attributes[.creationDate] as? Date == created)
        #expect(attributes[.modificationDate] as? Date == modified)
        #expect(getxattr(fixture.url.path, "com.apple.metadata:_kMDItemUserTags", nil, 0, 0, 0) == 4)
        #expect(getxattr(fixture.url.path, "com.example.record-of-the-old-item", nil, 0, 0, 0) == -1)
    }

    @Test func prefersAnIdenticalFileOnThisMac() async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        try fixture.drive.addFile("Archive/Reel copy.mov", fixture.contents)
        fixture.drive.mounted = []
        #expect(try await fixture.restorer.restore(try fixture.file()) == .replaced(isConfirmed: true))
        try fixture.expectRestored()
    }

    /// Another copy of the same file may have been emptied too, or be online-only.
    @Test func skipsCopiesWithoutContents() async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        try fixture.drive.addEmptiedFile("A/Reel.mov", fixture.contents)
        try fixture.drive.system.clear(try fixture.drive.addFile("B/Reel.mov", fixture.contents))
        let file = try fixture.file()
        fixture.drive.mounted = []
        await #expect(throws: EmptiedFileError.noSource(share: "Work")) { try await fixture.restorer.restore(file) }
        try fixture.expectUntouched(file)
        // The share can be mounted more than once, and one of the mounts may be another server's.
        fixture.drive.mounted = [fixture.drive.root.appendingPathComponent("Elsewhere").path, fixture.drive.share.path]
        #expect(try await fixture.restorer.restore(file) == .replaced(isConfirmed: true))
        try fixture.expectRestored()
    }

    @Test func usesACopyTheUserChose() async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        fixture.drive.mounted = []
        let file = try fixture.file()
        let chosen = fixture.drive.root.appendingPathComponent("From a backup.mov")
        try Data("too short".utf8).write(to: chosen)
        await #expect(throws: EmptiedFileError.wrongSize(found: 9, expected: 21)) { try await fixture.restorer.restore(file, from: chosen) }
        try fixture.expectUntouched(file)
        // The right size, but something else. Only Synology's own hash can tell.
        try Data("footage nobody needs!".utf8).write(to: chosen)
        await #expect(throws: EmptiedFileError.differentContents) { try await fixture.restorer.restore(file, from: chosen) }
        try fixture.expectUntouched(file)
        try Data(fixture.contents.utf8).write(to: chosen)
        #expect(try await fixture.restorer.restore(file, from: chosen) == .replaced(isConfirmed: true))
        try fixture.expectRestored()
        #expect(try String(contentsOf: chosen, encoding: .utf8) == fixture.contents)
    }

    /// macOS sometimes gets the new copy's record wrong too. That copy must never take the file's place.
    @Test func triesAgainWhenMacOSWouldEmptyTheNewCopyToo() async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        fixture.drive.badRecords = 2
        #expect(try await fixture.restorer.restore(try fixture.file()) == .replaced(isConfirmed: true))
        try fixture.expectRestored()
        #expect(fixture.drive.cleared.count == 3)
    }

    @Test func givesUpAfterThreeCopiesAndLeavesTheOriginal() async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let file = try fixture.file()
        fixture.drive.badRecords = 3
        await #expect(throws: EmptiedFileError.notKept) { try await fixture.restorer.restore(file) }
        try fixture.expectUntouched(file)
        fixture.drive.uploadFailures = 3
        await #expect(throws: EmptiedFileError.notUploaded) { try await fixture.restorer.restore(file) }
        try fixture.expectUntouched(file)
    }

    @Test func aFailedUploadGetsANewCopy() async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        fixture.drive.uploadFailures = 1
        #expect(try await fixture.restorer.restore(try fixture.file()) == .replaced(isConfirmed: true))
        try fixture.expectRestored()
    }

    @Test func goesOnWhenMacOSWillNotClearTheCopy() async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        fixture.drive.refusesToClear = true
        #expect(try await fixture.restorer.restore(try fixture.file()) == .replaced(isConfirmed: true))
        try fixture.expectRestored()
    }

    @Test func stopsWhenTheUploadTakesTooLong() async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let file = try fixture.file()
        fixture.drive.checksUntilUploaded = .max
        await #expect(throws: EmptiedFileError.timedOut("Synology Drive didn’t finish uploading the new copy.")) { try await fixture.restorer.restore(file) }
        try fixture.expectUntouched(file)
        #expect(fixture.drive.paused >= .seconds(1800))
    }

    @Test func needsRoomForTheCopyAndTheCheck() async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let file = try fixture.file(), required = 42 + DiskSpacePolicy().reserve
        fixture.drive.freeSpace = required - 1
        await #expect(throws: EmptiedFileError.notEnoughSpace(available: required - 1, required: required)) { try await fixture.restorer.restore(file) }
        try fixture.expectUntouched(file)
    }

    @Test func anOnlineOnlyFileIsDownloadedFirst() async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        // macOS has the right size after all: its own download brings the contents back.
        let healthy = try fixture.drive.addFile("Healthy.mov", "online")
        try fixture.drive.system.clear(healthy)
        try fixture.drive.empty(healthy)
        var file = try #require(try fixture.drive.emptied("Healthy.mov"))
        file.isOnlineOnly = true
        #expect(try await fixture.restorer.restore(file) == .downloaded)
        #expect(try String(contentsOf: healthy, encoding: .utf8) == "online")
        #expect(try fixture.drive.record("Healthy.mov")?.id == file.itemID)

        // This one comes back empty, so it's replaced, and then it's online-only again as before.
        try fixture.drive.system.clear(fixture.url)
        try fixture.drive.empty(fixture.url)
        file = try fixture.file()
        file.isOnlineOnly = true
        #expect(try await fixture.restorer.restore(file) == .replaced(isConfirmed: true))
        #expect(fixture.drive.system.isOnlineOnly(fixture.url))
        try fixture.drive.system.download(fixture.url)
        try fixture.expectRestored()
    }

    // MARK: - Changes along the way

    @Test func leavesAFileThatChangedBeforeTheRestore() async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let file = try fixture.file()
        try Data("new work".utf8).write(to: fixture.url)
        await #expect(throws: EmptiedFileError.self) { try await fixture.restorer.restore(file) }
        #expect(try fixture.read() == "new work")
        #expect(try fixture.siblings == ["Reel.mov"])
    }

    /// The upload can take hours. Anything saved to the file meanwhile wins.
    @Test func neverReplacesAFileThatChangedDuringTheRestore() async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let file = try fixture.file(), url = fixture.url
        fixture.drive.beforeCheck = { drive, _ in
            drive.beforeCheck = nil
            try Data("new work".utf8).write(to: url)
        }
        await #expect(throws: EmptiedFileError.self) { try await fixture.restorer.restore(file) }
        #expect(try fixture.read() == "new work")
        #expect(try fixture.siblings == ["Reel.mov"])
        #expect(fixture.store.state.active == nil)
    }

    /// The file here still looks the same, but the NAS has a newer version that the old contents must not replace.
    @Test func neverReplacesAVersionSavedOnTheNASDuringTheRestore() async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let file = try fixture.file(), path = fixture.path
        fixture.drive.beforeCheck = { drive, _ in
            drive.beforeCheck = nil
            try drive.changeOnNAS(path, "a newer version of it")
        }
        await #expect(throws: EmptiedFileError.self) { try await fixture.restorer.restore(file) }
        let newer = try fixture.file()
        #expect(newer.hash != file.hash && newer.size == file.size && newer.inode == file.inode)
        try fixture.expectUntouched(newer)
    }

    /// Runs a restore in which something changes after the last look at the file and before the swap.
    private func restore(_ fixture: Fixture, changing change: @escaping @Sendable (_ original: URL, _ copy: URL) throws -> Void) async throws {
        let file = try fixture.file(), original = fixture.url
        fixture.drive.beforeSwap = { drive in
            let copy = try #require(drive.names.first { $0.contains(".__requeued-") })
            try change(original, drive.folder.appendingPathComponent(copy))
        }
        await #expect(throws: EmptiedFileError.self) { try await fixture.restorer.restore(file) }
        #expect(fixture.store.state.active == nil && fixture.workFolders.isEmpty)
    }

    @Test func keepsWhatIsSavedRightBeforeTheSwap() async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        try await restore(fixture) { original, _ in try Data("new work".utf8).write(to: original) }
        #expect(try fixture.read() == "new work")
        #expect(try fixture.siblings == ["Reel.mov"])
    }

    /// Another empty file under the same name isn't the one that was checked.
    @Test func keepsAFileThatTookTheNameRightBeforeTheSwap() async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        try await restore(fixture) { original, _ in
            try FileManager.default.removeItem(at: original)
            try Data().write(to: original)
        }
        #expect(try fixture.read() == "")
        #expect(try fixture.siblings == ["Reel.mov"])
    }

    @Test func neverPlacesAFileItDidNotMake() async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        try await restore(fixture) { _, copy in
            try FileManager.default.removeItem(at: copy)
            try Data("footage nobody needs!".utf8).write(to: copy)
        }
        #expect(try fixture.read() == "")
        let other = try #require(try fixture.siblings.first { $0.contains(".__requeued-") })
        #expect(try String(contentsOf: fixture.url.deletingLastPathComponent().appendingPathComponent(other), encoding: .utf8) == "footage nobody needs!")
    }

    /// After a crash between the two moves, only the saved record can tell where the file went.
    @Test func movesNothingItCannotWriteDownFirst() async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let file = try fixture.file(), root = fixture.store.root.path
        fixture.drive.beforeSwap = { _ in chmod(root, 0o500) }
        await #expect(throws: (any Error).self) { try await fixture.restorer.restore(file) }
        #expect(chmod(root, 0o700) == 0)
        #expect(try fixture.drive.emptied(fixture.path) == file)
        // The next launch removes what's left.
        #expect(try fixture.restorer.settle(try #require(fixture.store.state.active)) == .undone)
        try fixture.expectUntouched(file)
    }

    @Test func waitsForAnAppThatIsWritingTheFile() async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let file = try fixture.file()
        fixture.drive.openForWriting = [fixture.url.path]
        await #expect(throws: EmptiedFileError.self) { try await fixture.restorer.restore(file) }
        try fixture.expectUntouched(file)
    }

    /// A copy the user edited isn't this app's to delete anymore, whether its upload goes on or fails.
    @Test(arguments: [0, 1]) func keepsACopySomeoneEdited(uploadFailures: Int) async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let file = try fixture.file(), folder = fixture.url.deletingLastPathComponent()
        fixture.drive.uploadFailures = uploadFailures
        fixture.drive.beforeCheck = { drive, path in
            guard path.contains(".__requeued-") else { return }
            drive.beforeCheck = nil
            try Data("edited".utf8).write(to: URL(fileURLWithPath: path))
        }
        await #expect(throws: EmptiedFileError.self) { try await fixture.restorer.restore(file) }
        let copy = try #require(try fixture.siblings.first { $0.contains(".__requeued-") })
        #expect(try String(contentsOf: folder.appendingPathComponent(copy), encoding: .utf8) == "edited")
        #expect(try fixture.drive.emptied(fixture.path) == file)
        #expect(fixture.store.state.active == nil)
    }

    @Test func cancellingRemovesTheCopy() async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let file = try fixture.file(), restorer = fixture.restorer
        fixture.drive.holdUploads()
        let (uploading, signal) = AsyncStream.makeStream(of: Void.self)
        let task = Task { try await restorer.restore(file) { if $0 == .uploading { signal.finish() } } }
        for await _ in uploading {}
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        try fixture.expectUntouched(file)
    }

    @Test func reportsAFileWhoseNameSynologyDoesNotHaveYet() async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let path = fixture.url.path
        fixture.drive.beforeCheck = { _, checked in if checked == path { throw MonitoringError.blocked(reason: "No answer") } }
        #expect(try await fixture.restorer.restore(try fixture.file()) == .replaced(isConfirmed: false))
        #expect(try fixture.read() == fixture.contents)
        #expect(fixture.store.state.active == nil && fixture.workFolders.isEmpty)
    }

    // MARK: - After a crash

    /// Brings a restore to the state a crash would leave, using the same files and records.
    private func interrupted(_ fixture: Fixture, phase: EmptiedFileRestore.Phase, copyPublished: Bool = true,
                             originalSetAside: Bool = false, copyPlaced: Bool = false) throws -> EmptiedFileRestore {
        var record = try fixture.store.begin(try fixture.file(), in: fixture.drive.folder.path)
        try Data(fixture.contents.utf8).write(to: record.stagedURL)
        try FileManager.default.setAttributes([.modificationDate: record.file.modified], ofItemAtPath: record.stagedURL.path)
        let copy = fixture.url.deletingLastPathComponent().appendingPathComponent("Reel.__requeued-20261230-101500.mov")
        let made = record.stagedURL.deletingLastPathComponent().appendingPathComponent("Copy")
        #expect(try FileIdentity.clone(record.stagedURL, to: made))
        record.phase = phase
        record.copyPath = copy.path
        record.copyInode = try FileIntegrity.identity(made).inode
        try fixture.store.save(record)
        if copyPublished { try FileIntegrity.moveExclusively(made, copy) }
        if originalSetAside { try FileIntegrity.moveExclusively(fixture.url, record.setAsideURL) }
        if copyPlaced { try FileIntegrity.moveExclusively(copy, fixture.url) }
        return record
    }

    @Test func undoesARestoreThatHadNotReplacedAnything() throws {
        for (phase, published) in [(EmptiedFileRestore.Phase.staging, false), (.published, false), (.published, true), (.placing, true)] {
            let fixture = try Fixture(); defer { fixture.drive.remove() }
            let file = try fixture.file()
            let record = try interrupted(fixture, phase: phase, copyPublished: published)
            #expect(try fixture.restorer.settle(record) == .undone, "\(phase)")
            try fixture.expectUntouched(file)
        }
    }

    /// The empty original must never return to its name: macOS could send it to the NAS as a new, empty file.
    @Test func finishesARestoreThatHadSetTheOriginalAside() throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let record = try interrupted(fixture, phase: .placing, originalSetAside: true)
        #expect(try fixture.restorer.settle(record) == .finished)
        #expect(try fixture.read() == fixture.contents)
        #expect(try fixture.siblings == ["Reel.mov"])
        #expect(fixture.store.state.active == nil && fixture.workFolders.isEmpty)
    }

    @Test func usesTheWorkFoldersContentsWhenTheCopyIsGoneToo() throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let record = try interrupted(fixture, phase: .placing, originalSetAside: true)
        try FileManager.default.removeItem(atPath: try #require(record.copyPath))
        #expect(try fixture.restorer.settle(record) == .finished)
        #expect(try fixture.read() == fixture.contents)
        #expect(try fixture.siblings == ["Reel.mov"])
    }

    @Test func recognizesAFinishedRestore() throws {
        for phase in [EmptiedFileRestore.Phase.placing, .placed] {
            let fixture = try Fixture(); defer { fixture.drive.remove() }
            let record = try interrupted(fixture, phase: phase, originalSetAside: true, copyPlaced: true)
            #expect(try fixture.restorer.settle(record) == .finished)
            #expect(try fixture.read() == fixture.contents)
            #expect(try fixture.siblings == ["Reel.mov"])
            #expect(fixture.store.state.active == nil && fixture.workFolders.isEmpty)
        }
    }

    @Test func keepsTheContentsWhenAnotherFileTookTheName() throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let record = try interrupted(fixture, phase: .placing, originalSetAside: true)
        try Data("someone else’s".utf8).write(to: fixture.url)
        #expect(throws: EmptiedFileError.nameTaken("Reel.__requeued-20261230-101500.mov")) { try fixture.restorer.settle(record) }
        #expect(try fixture.read() == "someone else’s")
        #expect(try String(contentsOfFile: try #require(record.copyPath), encoding: .utf8) == fixture.contents)
        #expect(fixture.store.state.active == nil)
    }

    @Test func waitsForAFolderThatIsMissing() throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let record = try interrupted(fixture, phase: .placing, originalSetAside: true)
        let away = fixture.drive.root.appendingPathComponent("Away")
        try FileManager.default.moveItem(at: fixture.drive.folder, to: away)
        #expect(try fixture.restorer.settle(record) == .waiting)
        #expect(fixture.store.state.active == record)
        // Nothing else may start meanwhile.
        #expect(throws: EmptiedFileError.self) { try fixture.store.begin(record.file, in: record.syncedFolder) }
        try FileManager.default.moveItem(at: away, to: fixture.drive.folder)
        #expect(try fixture.restorer.settle(record) == .finished)
        #expect(try fixture.read() == fixture.contents)
    }

    // MARK: - The saved record

    @Test func savesItsRecordOutsideSyncedFolders() throws {
        let drive = try SynologyStandIn(); defer { drive.remove() }
        #expect(throws: EmptiedFileError.self) { try EmptiedFileStore(root: drive.root.appendingPathComponent("CloudStorage/Records")) }
        let link = drive.root.appendingPathComponent("Link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: drive.support)
        #expect(throws: EmptiedFileError.self) { try EmptiedFileStore(root: link.appendingPathComponent("Records")) }
    }

    @Test func readsItsRecordBackAndRefusesOneItCannotRead() throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let record = try interrupted(fixture, phase: .published)
        try fixture.store.update { $0.ignored = [record.file] }
        let reopened = try EmptiedFileStore(root: fixture.store.root)
        #expect(reopened.state == fixture.store.state && reopened.state.active == record)
        let saved = fixture.store.root.appendingPathComponent("State.json")
        #expect(try FileManager.default.attributesOfItem(atPath: saved.path)[.posixPermissions] as? Int == 0o600)
        try Data("{}{".utf8).write(to: saved)
        #expect(throws: EmptiedFileError.self) { try EmptiedFileStore(root: fixture.store.root) }
    }

    @Test func removesLeftoverFoldersOnlyWhenNothingIsUnfinished() throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let record = try interrupted(fixture, phase: .placing, originalSetAside: true)
        fixture.store.removeLeftovers()
        #expect(FileManager.default.fileExists(atPath: record.stagedURL.path))
        #expect(try fixture.restorer.settle(record) == .finished)
        let leftover = fixture.store.root.appendingPathComponent("Work/Old", isDirectory: true)
        try FileManager.default.createDirectory(at: leftover, withIntermediateDirectories: true)
        fixture.store.removeLeftovers()
        #expect(!FileManager.default.fileExists(atPath: leftover.path))
    }
}
