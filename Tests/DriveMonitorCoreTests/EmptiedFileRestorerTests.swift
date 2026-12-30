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
        /// What the temporary copies beside the file contain.
        var copies: [String] {
            get throws {
                try siblings.filter { $0.contains(".__requeued-") }
                    .map { try String(contentsOf: url.deletingLastPathComponent().appendingPathComponent($0), encoding: .utf8) }
            }
        }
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

    /// Saves into the same file, as many apps do, so that its inode says nothing. A few tools even keep the date.
    private static func edit(_ url: URL, _ contents: String, keepingDate: Bool = false) throws {
        let modified = try #require(try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate])
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: Data(contents.utf8))
        try handle.close()
        if keepingDate { try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path) }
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
    @Test(arguments: [false, true]) func neverReplacesAVersionSavedOnTheNASDuringTheRestore(rightBeforeTheSwap: Bool) async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let file = try fixture.file(), path = fixture.path
        if rightBeforeTheSwap {
            fixture.drive.beforeSwap = { try $0.changeOnNAS(path, "a newer version of it") }
        } else {
            fixture.drive.beforeCheck = { drive, _ in
                drive.beforeCheck = nil
                try drive.changeOnNAS(path, "a newer version of it")
            }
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

    @Test(arguments: [false, true]) func neverPlacesACopyThatWasEdited(keepingSizeAndDate: Bool) async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let file = try fixture.file(), edited = keepingSizeAndDate ? "FOOTAGE WORTH KEEPING" : "edited"
        try await restore(fixture) { _, copy in try Self.edit(copy, edited, keepingDate: keepingSizeAndDate) }
        #expect(try fixture.drive.emptied(fixture.path) == file)
        #expect(try fixture.copies == [edited])
    }

    /// macOS updates a file's metadata on its own. Only a change of the contents counts.
    @Test func placesACopyWhoseMetadataChanged() async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        fixture.drive.beforeSwap = { drive in
            let copy = drive.folder.appendingPathComponent(try #require(drive.names.first { $0.contains(".__requeued-") }))
            #expect(setxattr(copy.path, "com.example.status", [1], 1, 0, 0) == 0)
        }
        #expect(try await fixture.restorer.restore(try fixture.file()) == .replaced(isConfirmed: true))
        try fixture.expectRestored()
    }

    /// An app can open the old file right before the swap and save to it right after.
    @Test func keepsWhatAnAppSavedToTheOldFile() async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let file = try fixture.file(), store = fixture.store
        fixture.drive.beforeCheck = { drive, checked in
            guard checked == file.path else { return }
            drive.beforeCheck = nil
            try Data("new work".utf8).write(to: try #require(store.state.active).setAsideURL)
        }
        let error = await #expect(throws: EmptiedFileError.self) { try await fixture.restorer.restore(file) }
        #expect(try fixture.read() == fixture.contents)
        #expect(try fixture.copies == ["new work"])
        #expect(try error == .savedMeanwhile(#require(try fixture.siblings.first { $0 != "Reel.mov" })))
        #expect(store.state.active == nil && fixture.workFolders.isEmpty)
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

    enum Moment: CaseIterable { case uploading, uploadFailed, checking }

    /// A copy the user edited isn't this app's to delete anymore, however the restore goes on.
    @Test(arguments: Moment.allCases, [false, true]) func keepsACopySomeoneEdited(_ moment: Moment, keepingSizeAndDate: Bool) async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let file = try fixture.file(), drive = fixture.drive, edited = keepingSizeAndDate ? "FOOTAGE WORTH KEEPING" : "edited"
        let edit: @Sendable () throws -> Void = {
            guard let copy = drive.names.first(where: { $0.contains(".__requeued-") }) else { return }
            try Self.edit(drive.folder.appendingPathComponent(copy), edited, keepingDate: keepingSizeAndDate)
        }
        // macOS doesn't clear a file with changes that aren't uploaded.
        drive.refusesToClear = true
        drive.uploadFailures = moment == .uploadFailed ? 1 : 0
        if moment != .checking {
            drive.beforeCheck = { drive, _ in
                drive.beforeCheck = nil
                try edit()
            }
        }
        let error = await #expect(throws: EmptiedFileError.self) {
            try await fixture.restorer.restore(file) { if moment == .checking, $0 == .checking { try? edit() } }
        }
        #expect(try fixture.copies == [edited])
        #expect(try error == .copyLeftBehind(#require(try fixture.siblings.first { $0 != "Reel.mov" })))
        #expect(try drive.emptied(fixture.path) == file)
        #expect(fixture.store.state.active == nil)
    }

    /// The restore can stop while the copy's contents are only at Synology. Reading them would mean downloading them.
    @Test(arguments: [false, true]) func removesAnOnlineOnlyCopyUnlessItWasEditedElsewhere(edited: Bool) async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let file = try fixture.file(), drive = fixture.drive
        drive.answersDownloads = false
        let error = await #expect(throws: EmptiedFileError.self) {
            try await fixture.restorer.restore(file) { step in
                guard edited, step == .checking, let copy = drive.names.first(where: { $0.contains(".__requeued-") }) else { return }
                try? drive.changeOnNAS(copy, "edited on another Mac")
            }
        }
        if edited {
            #expect(try error == .copyLeftBehind(#require(try fixture.siblings.first { $0 != "Reel.mov" })))
            #expect(try drive.emptied(fixture.path) == file)
        } else {
            #expect(error == .timedOut("Synology Drive didn’t send the file back."))
            try fixture.expectUntouched(file)
        }
        #expect(drive.cleared.count == 1)
    }

    /// Clearing any other file could empty it. Even an empty one isn't this app's to delete.
    @Test(arguments: ["someone else’s", ""]) func leavesAFileAloneThatTookTheCopysPlace(contents: String) async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let drive = fixture.drive
        await #expect(throws: EmptiedFileError.self) {
            try await fixture.restorer.restore(try fixture.file()) { step in
                guard step == .checking, let copy = drive.names.first(where: { $0.contains(".__requeued-") }) else { return }
                try? FileManager.default.removeItem(at: drive.folder.appendingPathComponent(copy))
                _ = try? drive.addFile(copy, contents)
            }
        }
        #expect(drive.cleared.isEmpty)
        #expect(try fixture.copies == [contents])
    }

    /// Another file can take the name while the restore waits for Synology, or right after the last answer from there.
    @Test(arguments: [false, true]) func neverClearsAFileThatTookTheNameAfterTheRestore(afterTheLastAnswer: Bool) async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        var file = try fixture.file()
        file.isOnlineOnly = true
        let url = fixture.url, moved = fixture.drive.folder.appendingPathComponent("Moved.mov")
        let replace: @Sendable () throws -> Void = {
            try FileManager.default.moveItem(at: url, to: moved)
            try Data("new work".utf8).write(to: url)
        }
        let cleared = Mutex<[String]>([])
        var system = fixture.drive.system
        let evaluate = system.evaluate, clear = system.clear
        system.evaluate = { path in
            let answer = try await evaluate(path)
            if afterTheLastAnswer, path == url.path { try replace() }
            return answer
        }
        system.clear = { file in
            cleared.withLock { $0.append(file.lastPathComponent) }
            try clear(file)
        }
        let restorer = EmptiedFileRestorer(catalog: fixture.drive.catalog, store: fixture.store, system: system)
        let outcome = try await restorer.restore(file) { if !afterTheLastAnswer, $0 == .confirming { try? replace() } }
        #expect(outcome == .replaced(isConfirmed: afterTheLastAnswer))
        #expect(try fixture.read() == "new work")
        #expect(try String(contentsOf: moved, encoding: .utf8) == fixture.contents)
        let names = cleared.withLock { $0 }
        #expect(names.count == 1 && names[0].contains(".__requeued-"))
    }

    /// Waiting on would take half an hour or more.
    @Test func stopsWhenTheCopyIsRemovedDuringTheUpload() async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let file = try fixture.file()
        fixture.drive.beforeCheck = { drive, path in
            drive.beforeCheck = nil
            try FileManager.default.removeItem(atPath: path)
        }
        await #expect(throws: EmptiedFileError.changed("The new copy was changed or removed while it was uploading, so the file wasn’t replaced.")) {
            try await fixture.restorer.restore(file)
        }
        try fixture.expectUntouched(file)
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

    @Test(arguments: [false, true]) func reportsAFileWhoseNameSynologyDoesNotHaveYet(macOSAnswers: Bool) async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let path = fixture.url.path
        fixture.drive.beforeCheck = { drive, checked in
            guard checked == path else { return }
            drive.isPassingChangesOn = false
            if !macOSAnswers { throw MonitoringError.blocked(reason: "No answer") }
        }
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
        record.digest = try FileIntegrity.sha256(record.stagedURL)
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

    /// Nothing had been moved yet, so the other file is all that belongs there.
    @Test func undoesARestoreWhoseFileWasReplacedSince() throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let record = try interrupted(fixture, phase: .placing)
        try FileManager.default.removeItem(at: fixture.url)
        try Data("new work".utf8).write(to: fixture.url)
        #expect(try fixture.restorer.settle(record) == .undone)
        #expect(try fixture.read() == "new work")
        #expect(try fixture.siblings == ["Reel.mov"])
        #expect(fixture.store.state.active == nil && fixture.workFolders.isEmpty)
    }

    @Test(arguments: [EmptiedFileRestore.Phase.published, .placing]) func keepsAnEditedCopyAfterACrash(_ phase: EmptiedFileRestore.Phase) throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let file = try fixture.file(), record = try interrupted(fixture, phase: phase)
        let copy = try #require(record.copyURL)
        try Self.edit(copy, "FOOTAGE WORTH KEEPING", keepingDate: true)
        #expect(throws: EmptiedFileError.copyLeftBehind(copy.lastPathComponent)) { try fixture.restorer.settle(record) }
        #expect(try fixture.copies == ["FOOTAGE WORTH KEEPING"])
        #expect(try fixture.drive.emptied(fixture.path) == file)
        #expect(fixture.store.state.active == nil && fixture.workFolders.isEmpty)
    }

    /// It can have been renamed on another Mac. Then deleting the placeholder would delete that file.
    @Test func keepsAnOnlineOnlyCopyThatSynologyListsElsewhere() async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let record = try interrupted(fixture, phase: .published), copy = try #require(record.copyURL)
        fixture.drive.isPassingChangesOn = false
        for _ in 0..<2 { _ = try await fixture.drive.system.evaluate(copy.path) }
        try fixture.drive.system.clear(copy)
        #expect(throws: EmptiedFileError.copyLeftBehind(copy.lastPathComponent)) { try fixture.restorer.settle(record) }
        #expect(try fixture.siblings.count == 2)
        #expect(fixture.store.state.active == nil && fixture.workFolders.isEmpty)
    }

    /// The user may have removed the original, or it was lost. The copy could be all that's left of it.
    @Test func keepsTheCopyWhenTheOriginalIsInNeitherPlace() throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let record = try interrupted(fixture, phase: .placing, originalSetAside: true), copy = try #require(record.copyURL)
        try FileManager.default.removeItem(at: record.setAsideURL)
        #expect(throws: EmptiedFileError.copyLeftBehind(copy.lastPathComponent)) { try fixture.restorer.settle(record) }
        #expect(try fixture.copies == [fixture.contents])
        #expect(fixture.store.state.active == nil && fixture.workFolders.isEmpty)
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

    enum CopyChange: CaseIterable { case removed, emptied, cleared, edited, movedWithItsFolder }

    /// The copy was within everyone's reach, so it's checked again. The work folder still has the contents.
    @Test(arguments: CopyChange.allCases) func usesTheWorkFoldersContentsWhenTheCopyIsNotIntact(_ change: CopyChange) async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let record = try interrupted(fixture, phase: .placing, originalSetAside: true), copy = try #require(record.copyURL)
        let folder = fixture.url.deletingLastPathComponent(), moved = fixture.drive.folder.appendingPathComponent("Moved")
        switch change {
        case .removed: try FileManager.default.removeItem(at: copy)
        case .emptied: try fixture.drive.empty(copy)
        case .cleared:
            for _ in 0..<2 { _ = try await fixture.drive.system.evaluate(copy.path) }
            try fixture.drive.system.clear(copy)
        case .edited: try Self.edit(copy, "FOOTAGE WORTH KEEPING", keepingDate: true)
        case .movedWithItsFolder: try FileManager.default.moveItem(at: folder, to: moved)
        }
        if change == .edited {
            #expect(throws: EmptiedFileError.copyLeftBehind(copy.lastPathComponent)) { try fixture.restorer.settle(record) }
            #expect(try fixture.copies == ["FOOTAGE WORTH KEEPING"])
        } else {
            #expect(try fixture.restorer.settle(record) == .finished)
            #expect(try fixture.siblings == ["Reel.mov"])
        }
        #expect(try fixture.read() == fixture.contents)
        #expect(fixture.store.state.active == nil && fixture.workFolders.isEmpty)
    }

    @Test func neverPlacesDamagedContents() throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let record = try interrupted(fixture, phase: .placing, originalSetAside: true), copy = try #require(record.copyURL)
        try fixture.drive.empty(copy)
        try Self.edit(record.stagedURL, "FOOTAGE WORTH KEEPING", keepingDate: true)
        #expect(throws: EmptiedFileError.storage("Its saved contents are damaged.")) { try fixture.restorer.settle(record) }
        // Synology may still have the copy's contents, so everything stays as it is.
        #expect(try fixture.siblings == [copy.lastPathComponent])
        #expect(fixture.store.state.active == record && fixture.workFolders.count == 1)
    }

    /// The record names the file before it's moved. So the next recovery finds its own file under that name, not a leftover.
    @Test(arguments: [false, true]) func finishesARecoveryThatWasInterruptedBeforeItsMove(nameTaken: Bool) throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        var record = try interrupted(fixture, phase: .placing, copyPublished: false, originalSetAside: true)
        let beside = RetryNaming.fileName(stem: "Reel", extension: "mov", now: fixture.drive.clock, takenNames: ["Reel.mov"])
        if nameTaken { try Data("someone else’s".utf8).write(to: fixture.url) }
        record.copyPath = nameTaken ? fixture.url.deletingLastPathComponent().appendingPathComponent(beside).path : fixture.url.path
        record.copyInode = try FileIntegrity.identity(record.stagedURL).inode
        try fixture.store.save(record)
        if nameTaken {
            #expect(throws: EmptiedFileError.nameTaken(beside)) { try fixture.restorer.settle(record) }
            #expect(try fixture.read() == "someone else’s")
            #expect(try fixture.copies == [fixture.contents])
        } else {
            #expect(try fixture.restorer.settle(record) == .finished)
            #expect(try fixture.read() == fixture.contents)
            #expect(try fixture.siblings == ["Reel.mov"])
        }
        #expect(fixture.store.state.active == nil && fixture.workFolders.isEmpty)
    }

    /// The contents are out of the work folder, but the record of the restore couldn't be removed. Many apps save by replacing the file.
    @Test(arguments: [false, true], [false, true]) func endsARecoveryWhoseContentsWereChangedSince(nameTaken: Bool, removed: Bool) throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        var record = try interrupted(fixture, phase: .placing, copyPublished: false, originalSetAside: true)
        if nameTaken { try Data("someone else’s".utf8).write(to: fixture.url) }
        let place = nameTaken ? try #require(record.copyURL) : fixture.url
        record.copyPath = place.path
        record.copyInode = try FileIntegrity.identity(record.stagedURL).inode
        try fixture.store.save(record)
        try FileIntegrity.moveExclusively(record.stagedURL, place)
        if removed { try FileManager.default.removeItem(at: place) } else { try Data("new work".utf8).write(to: place, options: .atomic) }
        if nameTaken {
            #expect(throws: EmptiedFileError.nameTaken(place.lastPathComponent)) { try fixture.restorer.settle(record) }
            #expect(try fixture.read() == "someone else’s")
            #expect(try fixture.copies == (removed ? [] : ["new work"]))
        } else {
            #expect(try fixture.restorer.settle(record) == .finished)
            #expect(try fixture.siblings == (removed ? [] : ["Reel.mov"]))
            if !removed { #expect(try fixture.read() == "new work") }
        }
        #expect(fixture.store.state.active == nil && fixture.workFolders.isEmpty)
    }

    /// A crash can also hit the recovery, when the file is back but that isn't written down yet.
    @Test func finishesARecoveryThatWasInterruptedItself() throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let record = try interrupted(fixture, phase: .placing, originalSetAside: true), copy = try #require(record.copyURL)
        try Self.edit(copy, "edited")
        let url = fixture.url, root = fixture.store.root.path
        var system = fixture.drive.system
        system.isOnlineOnly = { _ in
            if FileManager.default.fileExists(atPath: url.path) { chmod(root, 0o500) }
            return false
        }
        #expect(throws: (any Error).self) { try EmptiedFileRestorer(catalog: fixture.drive.catalog, store: fixture.store, system: system).settle(record) }
        #expect(chmod(root, 0o700) == 0)
        #expect(try fixture.restorer.settle(try #require(fixture.store.state.active)) == .finished)
        #expect(try fixture.read() == fixture.contents)
        #expect(try fixture.copies == ["edited"])
        #expect(fixture.store.state.active == nil && fixture.workFolders.isEmpty)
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

    @Test func leavesARestoredFileAloneThatWasMovedSince() throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let record = try interrupted(fixture, phase: .placed, originalSetAside: true, copyPlaced: true)
        try FileManager.default.moveItem(at: fixture.url, to: fixture.drive.folder.appendingPathComponent("Moved.mov"))
        #expect(try fixture.restorer.settle(record) == .finished)
        #expect(try fixture.siblings.isEmpty)
        #expect(fixture.store.state.active == nil && fixture.workFolders.isEmpty)
    }

    @Test(arguments: [false, true]) func keepsTheContentsWhenAnotherFileTookTheName(copyWasEmptied: Bool) throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let record = try interrupted(fixture, phase: .placing, originalSetAside: true)
        if copyWasEmptied { try fixture.drive.empty(try #require(record.copyURL)) }
        try Data("someone else’s".utf8).write(to: fixture.url)
        let error = #expect(throws: EmptiedFileError.self) { try fixture.restorer.settle(record) }
        #expect(try fixture.read() == "someone else’s")
        #expect(try fixture.copies == [fixture.contents])
        #expect(try error == .nameTaken(#require(try fixture.siblings.first { $0 != "Reel.mov" })))
        #expect(fixture.store.state.active == nil && fixture.workFolders.isEmpty)
    }

    @Test(arguments: [false, true]) func keepsWhatAnAppSavedToTheOldFileBeforeACrash(folderMoved: Bool) throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let record = try interrupted(fixture, phase: .placed, originalSetAside: true, copyPlaced: true)
        try Data("new work".utf8).write(to: record.setAsideURL)
        let moved = fixture.drive.folder.appendingPathComponent("Moved")
        if folderMoved { try FileManager.default.moveItem(at: fixture.url.deletingLastPathComponent(), to: moved) }
        #expect(throws: EmptiedFileError.self) { try fixture.restorer.settle(record) }
        #expect(try String(contentsOf: folderMoved ? moved.appendingPathComponent("Reel.mov") : fixture.url, encoding: .utf8) == fixture.contents)
        #expect(try fixture.copies == ["new work"])
        #expect(fixture.store.state.active == nil && fixture.workFolders.isEmpty)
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
