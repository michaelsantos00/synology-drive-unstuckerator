import Darwin
import Foundation
import Synchronization
import Testing
@testable import DriveMonitorCore

/// The limit is for a wait that never ends. Then the report names the test instead of the whole run being stopped.
@Suite(.timeLimit(.minutes(5))) struct EmptiedFileRestorerTests {
    /// Everything a restore needs, with one emptied file in the synced folder.
    private final class Fixture: @unchecked Sendable {
        let drive: SynologyStandIn
        let store: EmptiedFileStore
        let restorer: EmptiedFileRestorer
        let url: URL
        let contents: String
        /// What the last cleanup left beside the file.
        private(set) var notes: [EmptiedFileNote] = []

        init(_ path: String = "Client/Reel.mov", contents: String = "footage worth keeping", remotePath: String = "/") throws {
            drive = try SynologyStandIn(remotePath: remotePath)
            store = try EmptiedFileStore(root: drive.support.appendingPathComponent("EmptiedFiles"))
            restorer = EmptiedFileRestorer(catalog: drive.catalog, store: store, system: drive.system)
            url = try drive.addEmptiedFile(path, contents)
            self.contents = contents
        }

        /// Does what the service does: the restore, the cleanup however that ended, and then forgetting it.
        @discardableResult
        func restore(_ file: EmptiedFile? = nil, from chosen: URL? = nil, with other: EmptiedFileRestorer? = nil,
                     report: EmptiedFileRestorer.Report = { _ in }) async throws -> EmptiedFileRestorer.Outcome {
            let result: Result<EmptiedFileRestorer.Outcome, Error>
            do { result = .success(try await (other ?? restorer).restore(try file ?? self.file(), from: chosen, report: report)) }
            catch { result = .failure(error) }
            // Canceling the restore doesn't stop this.
            if store.state.active != nil { _ = try await Task { try await self.settle(with: other) }.value }
            return try result.get()
        }

        /// Cleans up twice, as the service may have to. That must come to the same.
        @discardableResult
        func settle(with other: EmptiedFileRestorer? = nil) async throws -> EmptiedFileRestorer.Settlement {
            let settlement = try await (other ?? restorer).settle(try #require(store.state.active))
            switch settlement {
            case .finished(let left), .undone(let left):
                #expect(try await (other ?? restorer).settle(try #require(store.state.active)) == settlement)
                try store.finish(try #require(store.state.active))
                notes = left
            case .folderMissing, .openElsewhere: break
            }
            return settlement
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
        /// The name of the only other file in the folder.
        func sibling() throws -> String {
            let others = try siblings.filter { $0 != url.lastPathComponent }
            #expect(others.count == 1)
            return try #require(others.first)
        }
        var workFolders: [String] { (try? FileManager.default.contentsOfDirectory(atPath: store.root.appendingPathComponent("Work").path)) ?? [] }

        /// The file is back under its own name, will stay, and nothing else is left anywhere.
        func expectRestored(sourceLocation: SourceLocation = #_sourceLocation) throws {
            #expect(try read() == contents, sourceLocation: sourceLocation)
            #expect(try siblings == [url.lastPathComponent], sourceLocation: sourceLocation)
            #expect(drive.survivesClearing(url), sourceLocation: sourceLocation)
            #expect(store.state.active == nil && workFolders.isEmpty && notes.isEmpty, sourceLocation: sourceLocation)
        }

        /// The empty original is still there with its own record, and nothing else is left anywhere.
        func expectUntouched(_ file: EmptiedFile, sourceLocation: SourceLocation = #_sourceLocation) throws {
            #expect(try drive.emptied(path) == file, sourceLocation: sourceLocation)
            #expect(try siblings == [url.lastPathComponent], sourceLocation: sourceLocation)
            #expect(store.state.active == nil && workFolders.isEmpty && notes.isEmpty, sourceLocation: sourceLocation)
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

    /// macOS's own answer. On a busy Mac it can take longer than the app waits for it. The app then asks again a minute later.
    @Sendable private static func isReallyOpenForWriting(_ path: String) async throws -> Bool {
        let deadline = ContinuousClock.now + .seconds(60)
        while true {
            do { return try await SystemOpenWriteProbe().isOpenForWriting(path: path) } catch {
                guard ContinuousClock.now < deadline else { throw error }
                try await Task.sleep(for: .milliseconds(200))
            }
        }
    }

    @Test func restoresFromTheMountedShare() async throws {
        let fixture = try Fixture(remotePath: "/Projects/"); defer { fixture.drive.remove() }
        let file = try fixture.file()
        let steps = Mutex<[EmptiedFileStep]>([])
        let outcome = try await fixture.restore(file) { step in steps.withLock { $0.append(step) } }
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
        _ = try await fixture.restore(try fixture.file())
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
        #expect(try await fixture.restore(try fixture.file()) == .replaced(isConfirmed: true))
        try fixture.expectRestored()
    }

    /// Another copy of the same file may have been emptied too, or be online-only.
    @Test func skipsCopiesWithoutContents() async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        try fixture.drive.addEmptiedFile("A/Reel.mov", fixture.contents)
        try fixture.drive.system.clear(try fixture.drive.addFile("B/Reel.mov", fixture.contents))
        let file = try fixture.file()
        fixture.drive.mounted = []
        await #expect(throws: EmptiedFileError.noSource(share: "Work")) { try await fixture.restore(file) }
        try fixture.expectUntouched(file)
        // The share can be mounted more than once, and one of the mounts may be another server's.
        fixture.drive.mounted = [fixture.drive.root.appendingPathComponent("Elsewhere").path, fixture.drive.share.path]
        #expect(try await fixture.restore(file) == .replaced(isConfirmed: true))
        try fixture.expectRestored()
    }

    @Test func usesACopyTheUserChose() async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        fixture.drive.mounted = []
        let file = try fixture.file()
        let chosen = fixture.drive.root.appendingPathComponent("From a backup.mov")
        try Data("too short".utf8).write(to: chosen)
        let steps = Mutex<[EmptiedFileStep]>([])
        await #expect(throws: EmptiedFileError.wrongSize(found: 9, expected: 21)) {
            try await fixture.restore(file, from: chosen) { step in steps.withLock { $0.append(step) } }
        }
        // It could be a very large file, so this comes before copying anything.
        #expect(steps.withLock { $0 } == [.preparing])
        try fixture.expectUntouched(file)
        // The right size, but something else. Only Synology's own hash can tell.
        try Data("footage nobody needs!".utf8).write(to: chosen)
        await #expect(throws: EmptiedFileError.differentContents) { try await fixture.restore(file, from: chosen) }
        try fixture.expectUntouched(file)
        try Data(fixture.contents.utf8).write(to: chosen)
        #expect(try await fixture.restore(file, from: chosen) == .replaced(isConfirmed: true))
        try fixture.expectRestored()
        #expect(try String(contentsOf: chosen, encoding: .utf8) == fixture.contents)
    }

    /// macOS sometimes gets the new copy's record wrong too. That copy must never take the file's place.
    @Test func triesAgainWhenMacOSWouldEmptyTheNewCopyToo() async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        fixture.drive.badRecords = 2
        #expect(try await fixture.restore(try fixture.file()) == .replaced(isConfirmed: true))
        try fixture.expectRestored()
        #expect(fixture.drive.cleared.count == 3)
    }

    @Test func givesUpAfterThreeCopiesAndLeavesTheOriginal() async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let file = try fixture.file()
        fixture.drive.badRecords = 3
        await #expect(throws: EmptiedFileError.notKept) { try await fixture.restore(file) }
        try fixture.expectUntouched(file)
        fixture.drive.uploadFailures = 3
        await #expect(throws: EmptiedFileError.notUploaded) { try await fixture.restore(file) }
        try fixture.expectUntouched(file)
    }

    @Test func aFailedUploadGetsANewCopy() async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        fixture.drive.uploadFailures = 1
        #expect(try await fixture.restore(try fixture.file()) == .replaced(isConfirmed: true))
        try fixture.expectRestored()
    }

    @Test func goesOnWhenMacOSWillNotClearTheCopy() async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        fixture.drive.refusesToClear = true
        #expect(try await fixture.restore(try fixture.file()) == .replaced(isConfirmed: true))
        try fixture.expectRestored()
    }

    @Test func stopsWhenTheUploadTakesTooLong() async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let file = try fixture.file()
        fixture.drive.checksUntilUploaded = .max
        await #expect(throws: EmptiedFileError.timedOut("Synology Drive didn’t finish uploading the new copy.")) { try await fixture.restore(file) }
        try fixture.expectUntouched(file)
        #expect(fixture.drive.paused >= .seconds(1800))
    }

    /// One busy moment mustn't cost an upload that may have taken hours. Until there is an answer, the restore can still be canceled.
    @Test func asksAgainWhenMacOSCannotTellWhetherAnAppIsWriting() async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let steps = Mutex<[EmptiedFileStep]>([]), questions = Mutex(0)
        fixture.drive.beforeSwap = { _ in
            #expect(steps.withLock { $0.last } == .checking)
            guard questions.withLock({ $0 += 1; return $0 }) > 3 else { throw MonitoringError.blocked(reason: "No answer") }
        }
        #expect(try await fixture.restore(try fixture.file()) { step in steps.withLock { $0.append(step) } } == .replaced(isConfirmed: true))
        try fixture.expectRestored()
        #expect(questions.withLock { $0 } == 4 && fixture.drive.cleared.count == 1)
    }

    /// It asks for half an hour, no matter whether the answer fails at once or only after its own time limit.
    @Test(arguments: [0, 30]) func stopsWhenMacOSNeverTellsWhetherAnAppIsWriting(secondsPerAnswer: Int) async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let file = try fixture.file(), asked = Mutex<[Duration]>([])
        fixture.drive.answerTime = .seconds(secondsPerAnswer)
        fixture.drive.beforeSwap = { drive in
            asked.withLock { $0.append(drive.uptime) }
            throw MonitoringError.blocked(reason: "No answer")
        }
        await #expect(throws: EmptiedFileError.timedOut("macOS couldn’t tell whether an app has the file open. A shared folder that doesn’t respond can cause this.")) {
            try await fixture.restore(file)
        }
        try fixture.expectUntouched(file)
        let times = asked.withLock { $0 }, first = try #require(times.first), last = try #require(times.last)
        #expect(last - first >= .seconds(1800) && last - first < .seconds(1860))
        #expect(fixture.drive.cleared.count == 1)
    }

    /// An app can open the file, or someone can save another version, while the restore waits for an answer.
    @Test(arguments: [false, true]) func looksAgainAtEverythingAfterWaiting(savedOnNAS: Bool) async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let file = try fixture.file(), questions = Mutex(0)
        fixture.drive.beforeSwap = { drive in
            guard questions.withLock({ $0 += 1; return $0 }) == 1 else { return }
            if savedOnNAS { try drive.changeOnNAS("Client/Reel.mov", "someone else’s edit") } else { drive.openInAnApp(URL(fileURLWithPath: file.path)) }
            throw MonitoringError.blocked(reason: "No answer")
        }
        await #expect(throws: EmptiedFileError.changed(savedOnNAS ? "This file changed since it was found, so it wasn’t replaced."
            : "An app has this file open for writing, so it wasn’t replaced. Close it there and try again.")) { try await fixture.restore(file) }
        #expect(try fixture.read() == "" && fixture.siblings == ["Reel.mov"])
    }

    /// Synology's records can't be read while it writes to them. Right before the swap, the restore starts over with its last questions,
    /// and until then it can be canceled again.
    @Test(arguments: [false, true]) func waitsForSynologysRecords(atTheSwap: Bool) async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let file = try fixture.file(), questions = Mutex(0), steps = Mutex<[EmptiedFileStep]>([])
        let journal = fixture.drive.data.appendingPathComponent("session/22/db/file.db-journal")
        fixture.drive.duringPause = { _ in try? FileManager.default.removeItem(at: journal) }
        if atTheSwap {
            fixture.drive.beforeSwap = { _ in
                #expect(steps.withLock { $0.last } == .checking)
                if questions.withLock({ $0 += 1; return $0 }) == 1 { try Data().write(to: journal) }
            }
        } else {
            try Data().write(to: journal)
        }
        #expect(try await fixture.restore(file) { step in steps.withLock { $0.append(step) } } == .replaced(isConfirmed: true))
        try fixture.expectRestored()
        #expect(questions.withLock { $0 } == (atTheSwap ? 2 : 0) && fixture.drive.cleared.count == 1)
    }

    @Test func goesOnWithTheNextCopyWhenMacOSIsBusyInBetween() async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let questions = Mutex(0)
        fixture.drive.badRecords = 1
        fixture.drive.beforeDeletion = { _, _ in
            if questions.withLock({ $0 += 1; return $0 }) == 1 { throw MonitoringError.blocked(reason: "No answer") }
        }
        #expect(try await fixture.restore(try fixture.file()) == .replaced(isConfirmed: true))
        try fixture.expectRestored()
        #expect(fixture.drive.cleared.count == 2)
    }

    /// When the Mac wakes up, any date set as a limit has passed, although nothing went wrong.
    @Test(arguments: [EmptiedFileStep.uploading, .checking, .confirming]) func goesOnAfterTheMacSlept(during step: EmptiedFileStep) async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let drive = fixture.drive, pauses = Mutex(0)
        if step == .uploading { drive.checksUntilUploaded = 5 }
        drive.duringPause = { drive in
            drive.clock += 8 * 3600
            guard pauses.withLock({ $0 += 1; return $0 }) == 6 else { return }
            (drive.answersDownloads, drive.isPassingChangesOn) = (true, true)
        }
        let outcome = try await fixture.restore(try fixture.file()) { current in
            guard current == step else { return }
            if step == .checking { drive.answersDownloads = false }
            if step == .confirming { drive.isPassingChangesOn = false }
        }
        #expect(outcome == .replaced(isConfirmed: true))
        #expect(pauses.withLock { $0 } >= 6)
        try fixture.expectRestored()
    }

    @Test func needsRoomForTheCopyAndTheCheck() async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let file = try fixture.file(), required = 42 + DiskSpacePolicy().reserve
        fixture.drive.freeSpace = required - 1
        await #expect(throws: EmptiedFileError.notEnoughSpace(available: required - 1, required: required)) { try await fixture.restore(file) }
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
        #expect(try await fixture.restore(file) == .downloaded)
        #expect(try String(contentsOf: healthy, encoding: .utf8) == "online")
        #expect(try fixture.drive.record("Healthy.mov")?.id == file.itemID)

        // This one comes back empty, so it's replaced, and then it's online-only again as before.
        try fixture.drive.system.clear(fixture.url)
        try fixture.drive.empty(fixture.url)
        file = try fixture.file()
        file.isOnlineOnly = true
        #expect(try await fixture.restore(file) == .replaced(isConfirmed: true))
        #expect(fixture.drive.system.isOnlineOnly(fixture.url))
        try fixture.drive.system.download(fixture.url)
        try fixture.expectRestored()
    }

    // MARK: - Changes along the way

    @Test func leavesAFileThatChangedBeforeTheRestore() async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let file = try fixture.file()
        try Data("new work".utf8).write(to: fixture.url)
        await #expect(throws: EmptiedFileError.self) { try await fixture.restore(file) }
        #expect(try fixture.read() == "new work")
        #expect(try fixture.siblings == ["Reel.mov"])
    }

    /// The upload can take hours. Whatever someone does with the file meanwhile wins.
    @Test(arguments: [false, true]) func neverReplacesAFileThatChangedDuringTheRestore(wasRemoved: Bool) async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let file = try fixture.file(), url = fixture.url
        fixture.drive.beforeCheck = { drive, _ in
            drive.beforeCheck = nil
            if wasRemoved { try FileManager.default.removeItem(at: url) } else { try Data("new work".utf8).write(to: url) }
        }
        await #expect(throws: EmptiedFileError.changed("This file changed since it was found, so it wasn’t replaced.")) { try await fixture.restore(file) }
        #expect(try fixture.siblings == (wasRemoved ? [] : ["Reel.mov"]))
        if !wasRemoved { #expect(try fixture.read() == "new work") }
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
        await #expect(throws: EmptiedFileError.self) { try await fixture.restore(file) }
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
        await #expect(throws: EmptiedFileError.self) { try await fixture.restore(file) }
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

    /// Nothing may be moved at a place that isn't on record: a crash there couldn't be cleaned up.
    @Test func leavesAFolderAloneThatWasRenamedRightBeforeTheSwap() async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let file = try fixture.file(), moved = fixture.drive.folder.appendingPathComponent("Moved")
        var system = fixture.drive.system
        let isOpenForWriting = system.isOpenForWriting
        system.isOpenForWriting = { path in
            let answer = try await isOpenForWriting(path)
            if path == file.path { try FileManager.default.moveItem(at: URL(fileURLWithPath: path).deletingLastPathComponent(), to: moved) }
            return answer
        }
        let restorer = EmptiedFileRestorer(catalog: fixture.drive.catalog, store: fixture.store, system: system)
        await #expect(throws: EmptiedFileError.changed("The new copy was changed, moved, or removed, so the file wasn’t replaced.")) {
            try await fixture.restore(file, with: restorer)
        }
        #expect(LocalFileState(moved.appendingPathComponent("Reel.mov").path)?.inode == file.inode)
        guard case .copyMoved(let name, folder: "Moved")? = fixture.notes.first else { return #expect(Bool(false), "It didn’t say where the copy is.") }
        #expect(try String(contentsOf: moved.appendingPathComponent(name), encoding: .utf8) == fixture.contents)
        #expect(LocalFileState.isGone(fixture.url.deletingLastPathComponent().path))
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
        #expect(try await fixture.restore(try fixture.file()) == .replaced(isConfirmed: true))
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
        #expect(try await fixture.restore(file) == .replaced(isConfirmed: true))
        #expect(try fixture.read() == fixture.contents)
        #expect(try fixture.copies == ["new work"])
        #expect(try fixture.notes == [.savedMeanwhile(fixture.sibling())])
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
        #expect(try await fixture.settle() == .undone([]))
        try fixture.expectUntouched(file)
    }

    @Test func waitsForAnAppThatIsWritingTheFile() async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let file = try fixture.file()
        fixture.drive.openInAnApp(fixture.url)
        await #expect(throws: EmptiedFileError.self) { try await fixture.restore(file) }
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
        await #expect(throws: EmptiedFileError.self) {
            try await fixture.restore(file) { if moment == .checking, $0 == .checking { try? edit() } }
        }
        #expect(try fixture.copies == [edited])
        #expect(try fixture.notes == [.copyLeftBehind(fixture.sibling())])
        #expect(try drive.emptied(fixture.path) == file)
        #expect(fixture.store.state.active == nil)
    }

    /// The restore can stop while the copy's contents are only at Synology. Reading them would mean downloading them.
    @Test(arguments: [false, true]) func removesAnOnlineOnlyCopyUnlessItWasEditedElsewhere(edited: Bool) async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let file = try fixture.file(), drive = fixture.drive
        drive.answersDownloads = false
        await #expect(throws: EmptiedFileError.timedOut("Synology Drive didn’t send the file back.")) {
            try await fixture.restore(file) { step in
                guard edited, step == .checking, let copy = drive.names.first(where: { $0.contains(".__requeued-") }) else { return }
                try? drive.changeOnNAS(copy, "edited on another Mac")
            }
        }
        if edited {
            #expect(try fixture.notes == [.copyLeftBehind(fixture.sibling())])
            #expect(try drive.emptied(fixture.path) == file)
        } else {
            try fixture.expectUntouched(file)
        }
        #expect(drive.cleared.count == 1)
    }

    /// Clearing any other file could empty it. Even an empty one isn't this app's to delete.
    @Test(arguments: ["someone else’s", ""]) func leavesAFileAloneThatTookTheCopysPlace(contents: String) async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let drive = fixture.drive
        await #expect(throws: EmptiedFileError.self) {
            try await fixture.restore(try fixture.file()) { step in
                guard step == .checking, let copy = drive.names.first(where: { $0.contains(".__requeued-") }) else { return }
                try? FileManager.default.removeItem(at: drive.folder.appendingPathComponent(copy))
                _ = try? drive.addFile(copy, contents)
            }
        }
        #expect(drive.cleared.isEmpty)
        #expect(try fixture.copies == [contents])
        #expect(try fixture.notes == [.copyLeftBehind(fixture.sibling())])
    }

    enum Interference: CaseIterable { case whileComparing, whileAskingForWriters }

    /// Many apps save by putting a new file in the old one's place. That can happen after the copy was recognized and before it's deleted.
    @Test(arguments: [false, true], Interference.allCases) func neverDeletesAFileThatTookTheCopysPlaceMeanwhile(isOnlineOnly: Bool, _ moment: Interference) async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let file = try fixture.file(), drive = fixture.drive
        let copy = try #require(try interrupted(fixture, phase: .published).copy).url
        if isOnlineOnly {
            for _ in 0..<2 { _ = try await drive.system.evaluate(copy.path) }
            try drive.system.clear(copy)
        }
        let isDone = Mutex(false)
        let replace: @Sendable () -> Void = {
            guard !isDone.withLock({ done in defer { done = true }; return done }) else { return }
            try? Data("someone else’s".utf8).write(to: copy, options: .atomic)
        }
        var system = drive.system
        if moment == .whileComparing {
            let answer = system.isOnlineOnly
            system.isOnlineOnly = { url in
                let isOnlineOnly = answer(url)
                if url == copy { replace() }
                return isOnlineOnly
            }
        } else {
            drive.beforeDeletion = { _, _ in replace() }
        }
        let restorer = EmptiedFileRestorer(catalog: drive.catalog, store: fixture.store, system: system)
        #expect(try await fixture.settle(with: restorer) == .undone([.copyLeftBehind(copy.lastPathComponent)]))
        #expect(isDone.withLock { $0 })
        #expect(try fixture.copies == ["someone else’s"])
        #expect(try drive.emptied(fixture.path) == file)
    }

    /// What the app is about to save would be lost.
    @Test func keepsACopyThatIsOpenInAnApp() async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let file = try fixture.file()
        fixture.drive.uploadFailures = 1
        await #expect(throws: EmptiedFileError.changed("The new copy was changed, moved, or is open in an app, so the file wasn’t replaced.")) {
            try await fixture.restore(file) { step in
                guard step == .uploading, let copy = fixture.drive.names.first(where: { $0.contains(".__requeued-") }) else { return }
                fixture.drive.openInAnApp(fixture.drive.folder.appendingPathComponent(copy))
            }
        }
        #expect(try fixture.copies == [fixture.contents])
        #expect(try fixture.notes == [.copyLeftBehind(fixture.sibling())])
        #expect(try fixture.drive.emptied(fixture.path) == file)
    }

    /// An app that coordinates its work with others can have its turn first, and the file open by the time the deletion gets its own.
    @Test func keepsACopyThatAnAppOpenedWhileTheDeletionWaited() async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let copy = try #require(try interrupted(fixture, phase: .published).copy)
        var system = fixture.drive.system
        let isOnlineOnly = system.isOnlineOnly, comparing = DispatchSemaphore(value: 0)
        system.isOnlineOnly = { url in
            comparing.signal()
            return isOnlineOnly(url)
        }
        system.isOpenForWriting = Self.isReallyOpenForWriting
        let restorer = EmptiedFileRestorer(catalog: fixture.drive.catalog, store: fixture.store, system: system)
        var cleanup: Task<EmptiedFileRestorer.Settlement, any Error>?
        var opened: Result<FileHandle, any Error>?, coordinationError: NSError?
        NSFileCoordinator().coordinate(writingItemAt: copy.url, options: .forMerging, error: &coordinationError) { _ in
            cleanup = Task.detached { try await fixture.settle(with: restorer) }
            _ = comparing.wait(timeout: .now() + 5)
            // By now the deletion waits for this. If it's late, it sees the open file at once.
            Thread.sleep(forTimeInterval: 0.3)
            opened = Result { try FileHandle(forWritingTo: copy.url) }
        }
        #expect(coordinationError == nil)
        let app = try #require(opened).get()
        defer { try? app.close() }
        #expect(try await #require(cleanup).value == .undone([.copyLeftBehind(copy.name)]))
        try app.truncate(atOffset: 0)
        try app.write(contentsOf: Data("new work".utf8))
        #expect(try fixture.copies == ["new work"])
    }

    /// macOS updates a file's metadata on its own, also right before the deletion.
    @Test func removesACopyWhoseMetadataChangedMeanwhile() async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let file = try fixture.file()
        _ = try interrupted(fixture, phase: .published)
        fixture.drive.beforeDeletion = { drive, copy in
            drive.beforeDeletion = nil
            #expect(setxattr(copy.path, "com.example.status", [1], 1, 0, 0) == 0)
        }
        #expect(try await fixture.settle() == .undone([]))
        #expect(fixture.drive.beforeDeletion == nil)
        try fixture.expectUntouched(file)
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
        let outcome = try await fixture.restore(file, with: restorer) { if !afterTheLastAnswer, $0 == .confirming { try? replace() } }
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
        await #expect(throws: EmptiedFileError.changed("The new copy was changed, moved, or removed while it was uploading, so the file wasn’t replaced.")) {
            try await fixture.restore(file)
        }
        try fixture.expectUntouched(file)
    }

    enum Move: CaseIterable { case withItsFolder, alone, intoAClosedFolder, toTheTrash }

    /// Wherever it is now, it may be the user's. So it stays, and they learn about it unless they threw it away. A file that has its old
    /// name now is a second one they have to know about.
    @Test(arguments: Move.allCases, [false, true])
    func saysWhereACopyIsThatWasMovedDuringTheUpload(_ move: Move, nameIsTaken: Bool) async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let file = try fixture.file(), folder = fixture.url.deletingLastPathComponent(), copy = Mutex<(oldPlace: URL, moved: URL)?>(nil)
        let closed = fixture.drive.root.appendingPathComponent("Closed")
        defer { chmod(closed.path, 0o700) }
        fixture.drive.beforeCheck = { drive, path in
            drive.beforeCheck = nil
            let original = URL(fileURLWithPath: path), target = switch move {
            case .withItsFolder: drive.folder.appendingPathComponent("Moved/\(original.lastPathComponent)")
            case .alone: drive.folder.appendingPathComponent("Moved/Mine.mov")
            case .intoAClosedFolder: closed.appendingPathComponent("Mine.mov")
            case .toTheTrash: drive.root.appendingPathComponent(".Trash/\(original.lastPathComponent)")
            }
            if move == .withItsFolder {
                try FileManager.default.moveItem(at: folder, to: target.deletingLastPathComponent())
            } else {
                try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try FileManager.default.moveItem(at: original, to: target)
            }
            if move == .intoAClosedFolder { chmod(closed.path, 0) }
            if nameIsTaken {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try Data("someone else’s".utf8).write(to: original)
            }
            copy.withLock { $0 = (original, target) }
        }
        await #expect(throws: EmptiedFileError.changed("The new copy was changed, moved, or removed while it was uploading, so the file wasn’t replaced.")) {
            try await fixture.restore(file)
        }
        let (oldPlace, moved) = try #require(copy.withLock { $0 })
        chmod(closed.path, 0o700)
        #expect(try String(contentsOf: moved, encoding: .utf8) == fixture.contents)
        #expect((try? String(contentsOf: oldPlace, encoding: .utf8)) == (nameIsTaken ? "someone else’s" : nil))
        let notes: [EmptiedFileNote] = switch move {
        case .withItsFolder, .alone: [.copyMoved(moved.lastPathComponent, folder: "Moved")]
        case .intoAClosedFolder: [.copyMoved(oldPlace.lastPathComponent, folder: nil)]
        case .toTheTrash: []
        }
        #expect(fixture.notes == notes + (nameIsTaken ? [.copyLeftBehind(oldPlace.lastPathComponent)] : []))
        #expect(LocalFileState((move == .withItsFolder ? moved.deletingLastPathComponent() : folder).appendingPathComponent("Reel.mov").path)?.inode == file.inode)
        #expect(fixture.store.state.active == nil && fixture.workFolders.isEmpty)
    }

    @Test func cancellingRemovesTheCopy() async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let file = try fixture.file()
        fixture.drive.holdUploads()
        let (uploading, signal) = AsyncStream.makeStream(of: Void.self)
        let task = Task { try await fixture.restore(file) { if $0 == .uploading { signal.finish() } } }
        for await _ in uploading {}
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        try fixture.expectUntouched(file)
    }

    /// Nothing may appear in the synced folder anymore then, not even for a moment.
    @Test func cancellingRightAfterTheCopyPublishesNothing() async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let file = try fixture.file(), steps = Mutex<[EmptiedFileStep]>([])
        let task = Task {
            try await fixture.restore(file) { step in
                steps.withLock { $0.append(step) }
                if step == .copying(done: 21, total: 21) { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(steps.withLock { $0 }.last == .copying(done: 21, total: 21))
        try fixture.expectUntouched(file)
    }

    /// As on a failing disk. Synology's hash would tell as well, but only after the upload.
    @Test func neverPublishesACopyThatWasWrittenIncorrectly() async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let file = try fixture.file(), steps = Mutex<[EmptiedFileStep]>([])
        await #expect(throws: EmptiedFileError.storage("The copy couldn’t be written correctly. Nothing was changed.")) {
            try await fixture.restore(file) { step in
                steps.withLock { $0.append(step) }
                guard step == .copying(done: 21, total: 21), let record = fixture.store.state.active else { return }
                try? Data("footage worth keepinG".utf8).write(to: record.stagedURL)
            }
        }
        #expect(steps.withLock { $0 }.last == .copying(done: 21, total: 21))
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
        #expect(try await fixture.restore(try fixture.file()) == .replaced(isConfirmed: false))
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
        record.copy = try .init(path: phase == .placed ? fixture.url.path : copy.path, inode: FileIntegrity.identity(made).inode)
        try fixture.store.save(record)
        if copyPublished { try FileIntegrity.moveExclusively(made, copy) }
        if originalSetAside { try FileIntegrity.moveExclusively(fixture.url, record.setAsideURL) }
        if copyPlaced { try FileIntegrity.moveExclusively(copy, fixture.url) }
        return record
    }

    @Test func undoesARestoreThatHadNotReplacedAnything() async throws {
        for (phase, published) in [(EmptiedFileRestore.Phase.staging, false), (.published, false), (.published, true), (.placing, true)] {
            let fixture = try Fixture(); defer { fixture.drive.remove() }
            let file = try fixture.file()
            _ = try interrupted(fixture, phase: phase, copyPublished: published)
            #expect(try await fixture.settle() == .undone([]), "\(phase)")
            try fixture.expectUntouched(file)
        }
    }

    /// Nothing had been moved yet, so the other file is all that belongs there.
    @Test func undoesARestoreWhoseFileWasReplacedSince() async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        _ = try interrupted(fixture, phase: .placing)
        try FileManager.default.removeItem(at: fixture.url)
        try Data("new work".utf8).write(to: fixture.url)
        #expect(try await fixture.settle() == .undone([]))
        #expect(try fixture.read() == "new work")
        #expect(try fixture.siblings == ["Reel.mov"])
        #expect(fixture.workFolders.isEmpty)
    }

    @Test(arguments: [EmptiedFileRestore.Phase.published, .placing]) func keepsAnEditedCopyAfterACrash(_ phase: EmptiedFileRestore.Phase) async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let file = try fixture.file(), copy = try #require(try interrupted(fixture, phase: phase).copy)
        try Self.edit(copy.url, "FOOTAGE WORTH KEEPING", keepingDate: true)
        #expect(try await fixture.settle() == .undone([.copyLeftBehind(copy.name)]))
        #expect(try fixture.copies == ["FOOTAGE WORTH KEEPING"])
        #expect(try fixture.drive.emptied(fixture.path) == file)
        #expect(fixture.workFolders.isEmpty)
    }

    /// Nobody can tell then whether the copy is still there. It most likely is.
    @Test func reportsACopyInAFolderItCannotOpen() async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let file = try fixture.file(), copy = try #require(try interrupted(fixture, phase: .published).copy)
        let folder = copy.url.deletingLastPathComponent()
        chmod(folder.path, 0)
        defer { chmod(folder.path, 0o700) }
        #expect(try await fixture.settle() == .undone([.copyLeftBehind(copy.name)]))
        chmod(folder.path, 0o700)
        #expect(try fixture.copies == [fixture.contents])
        #expect(try fixture.drive.emptied(fixture.path) == file)
        #expect(fixture.workFolders.isEmpty)
    }

    /// It can have been renamed on another Mac. Then deleting the placeholder would delete that file.
    @Test func keepsAnOnlineOnlyCopyThatSynologyListsElsewhere() async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let copy = try #require(try interrupted(fixture, phase: .published).copy)
        fixture.drive.isPassingChangesOn = false
        for _ in 0..<2 { _ = try await fixture.drive.system.evaluate(copy.path) }
        try fixture.drive.system.clear(copy.url)
        #expect(try await fixture.settle() == .undone([.copyLeftBehind(copy.name)]))
        #expect(try fixture.siblings.count == 2)
        #expect(fixture.workFolders.isEmpty)
    }

    enum LastCopy: CaseIterable { case inPlace, moved, movedAndNameTaken }

    /// The user may have removed the original, or it was lost. The copy could be all that's left of it.
    @Test(arguments: LastCopy.allCases) func keepsTheCopyWhenTheOriginalIsInNeitherPlace(_ last: LastCopy) async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let record = try interrupted(fixture, phase: .placing, originalSetAside: true), copy = try #require(record.copy)
        try FileManager.default.removeItem(at: record.setAsideURL)
        let place = last == .inPlace ? copy.url : fixture.drive.folder.appendingPathComponent("Moved/Mine.mov")
        if last != .inPlace {
            try FileManager.default.createDirectory(at: place.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: copy.url, to: place)
        }
        if last == .movedAndNameTaken { try Data("someone else’s".utf8).write(to: copy.url) }
        let notes: [EmptiedFileNote] = switch last {
        case .inPlace: [.copyLeftBehind(copy.name)]
        case .moved: [.copyMoved("Mine.mov", folder: "Moved")]
        case .movedAndNameTaken: [.copyMoved("Mine.mov", folder: "Moved"), .copyLeftBehind(copy.name)]
        }
        #expect(try await fixture.settle() == .undone(notes))
        #expect(try String(contentsOf: place, encoding: .utf8) == fixture.contents)
        #expect(try fixture.siblings == (last == .moved ? [] : [copy.name]))
        #expect(fixture.workFolders.isEmpty)
    }

    /// The empty original must never return to its name: macOS could send it to the NAS as a new, empty file.
    @Test func finishesARestoreThatHadSetTheOriginalAside() async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        _ = try interrupted(fixture, phase: .placing, originalSetAside: true)
        #expect(try await fixture.settle() == .finished([]))
        #expect(try fixture.read() == fixture.contents)
        #expect(try fixture.siblings == ["Reel.mov"])
        #expect(fixture.workFolders.isEmpty)
    }

    enum CopyChange: CaseIterable { case removed, emptied, cleared, edited, movedWithItsFolder }

    /// The copy was within everyone's reach, so it's checked again. The work folder still has the contents.
    @Test(arguments: CopyChange.allCases) func usesTheWorkFoldersContentsWhenTheCopyIsNotIntact(_ change: CopyChange) async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let copy = try #require(try interrupted(fixture, phase: .placing, originalSetAside: true).copy)
        let folder = fixture.url.deletingLastPathComponent(), moved = fixture.drive.folder.appendingPathComponent("Moved")
        switch change {
        case .removed: try FileManager.default.removeItem(at: copy.url)
        case .emptied: try fixture.drive.empty(copy.url)
        case .cleared:
            for _ in 0..<2 { _ = try await fixture.drive.system.evaluate(copy.path) }
            try fixture.drive.system.clear(copy.url)
        case .edited: try Self.edit(copy.url, "FOOTAGE WORTH KEEPING", keepingDate: true)
        case .movedWithItsFolder: try FileManager.default.moveItem(at: folder, to: moved)
        }
        let notes: [EmptiedFileNote] = switch change {
        case .edited: [.copyLeftBehind(copy.name)]
        case .movedWithItsFolder: [.copyMoved(copy.name, folder: "Moved")]
        default: []
        }
        #expect(try await fixture.settle() == .finished(notes))
        #expect(try fixture.copies == (change == .edited ? ["FOOTAGE WORTH KEEPING"] : []))
        #expect(FileManager.default.fileExists(atPath: moved.appendingPathComponent(copy.name).path) == (change == .movedWithItsFolder))
        #expect(try fixture.read() == fixture.contents)
        #expect(fixture.workFolders.isEmpty)
    }

    enum RecordedVersion: CaseIterable { case same, newer, folder, empty, none, notSyncedAnymore, noSynologyDrive }

    /// While the app was away, someone can have saved a newer version on the NAS that isn't in this Mac's folder yet. Under its name, the
    /// restored contents would replace it there.
    @Test(arguments: RecordedVersion.allCases, [false, true])
    func neverTakesTheNameOfANewerVersionAfterACrash(_ version: RecordedVersion, copyWasEdited: Bool) async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let copy = try #require(try interrupted(fixture, phase: .placing, originalSetAside: true).copy), drive = fixture.drive
        if copyWasEdited { try Self.edit(copy.url, "edited") }
        let newer = "size = 8, hash = '\(SynologyStandIn.hash(Data("new work".utf8)))'"
        switch version {
        case .same: break
        case .newer: try drive.changeRecord(fixture.path, newer)
        case .folder: try drive.changeRecord(fixture.path, "type = 'folder', size = 0, hash = ''")
        case .empty: try drive.changeRecord(fixture.path, "size = 0, hash = '\(SynologyStandIn.hash(Data()))'")
        case .none: try drive.changeRecord(fixture.path, nil)
        case .notSyncedAnymore, .noSynologyDrive:
            // What it recorded last doesn't matter anymore.
            try drive.changeRecord(fixture.path, newer)
            if version == .notSyncedAnymore { try drive.saveTasks([]) } else { try FileManager.default.removeItem(at: drive.data) }
        }
        guard case .finished(var notes) = try await fixture.settle() else { return #expect(Bool(false), "It wasn’t finished.") }
        if copyWasEdited { #expect(notes.popLast() == .copyLeftBehind(copy.name)) }
        if [.newer, .folder, .empty].contains(version) {
            #expect(LocalFileState.isGone(fixture.url.path))
            guard case .nameTaken(let name)? = notes.popLast() else { return #expect(Bool(false), "It didn’t say where the contents are.") }
            #expect(try String(contentsOf: copy.url.deletingLastPathComponent().appendingPathComponent(name), encoding: .utf8) == fixture.contents)
            #expect(try fixture.siblings.count == (copyWasEdited ? 2 : 1))
        } else {
            #expect(try fixture.read() == fixture.contents)
            #expect(try fixture.copies == (copyWasEdited ? ["edited"] : []))
        }
        #expect(notes.isEmpty && fixture.workFolders.isEmpty)
    }

    /// Until that can be told, the contents are safe where they are.
    @Test(arguments: ["busy", "unreadable"], [false, true])
    func waitsWhileItCannotTellWhetherThereIsANewerVersion(_ records: String, copyWasEdited: Bool) async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let record = try interrupted(fixture, phase: .placing, originalSetAside: true), copy = try #require(record.copy)
        if copyWasEdited { try Self.edit(copy.url, "edited") }
        let folder = fixture.drive.data.appendingPathComponent("db"), journal = folder.appendingPathComponent("sys.sqlite-journal")
        if records == "busy" { try Data().write(to: journal) } else { chmod(folder.path, 0) }
        await #expect(throws: records == "busy" ? SynologyCatalogError.busy : .unreadable("Permission denied")) { try await fixture.settle() }
        #expect(try fixture.siblings == [copy.name] && fixture.store.state.active == record)
        if records == "busy" { try FileManager.default.removeItem(at: journal) } else { chmod(folder.path, 0o700) }
        #expect(try await fixture.settle() == .finished(copyWasEdited ? [.copyLeftBehind(copy.name)] : []))
        #expect(try fixture.read() == fixture.contents)
    }

    /// The app makes the recovery wait between its comparison and the move. If the recovery is late, it sees the change at once.
    @Test func neverPlacesACopyThatAnAppIsSaving() async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let copy = try #require(try interrupted(fixture, phase: .placing, originalSetAside: true).copy)
        var system = fixture.drive.system
        let isOnlineOnly = system.isOnlineOnly, comparing = DispatchSemaphore(value: 0)
        system.isOnlineOnly = { url in
            comparing.signal()
            return isOnlineOnly(url)
        }
        let restorer = EmptiedFileRestorer(catalog: fixture.drive.catalog, store: fixture.store, system: system)
        var first: Task<EmptiedFileRestorer.Settlement, any Error>?
        var coordinationError: NSError?, editError: (any Error)?
        NSFileCoordinator().coordinate(writingItemAt: copy.url, options: .forMerging, error: &coordinationError) { _ in
            first = Task.detached { try await fixture.settle(with: restorer) }
            _ = comparing.wait(timeout: .now() + 5)
            Thread.sleep(forTimeInterval: 0.2)
            do { try Self.edit(copy.url, "FOOTAGE WORTH KEEPING", keepingDate: true) } catch { editError = error }
        }
        #expect(coordinationError == nil && editError == nil)
        switch await first?.result {
        case .success(let settlement)?: #expect(settlement == .finished([.copyLeftBehind(copy.name)]))
        case .failure(let error)?:
            #expect(error as? EmptiedFileError == .changed("The new copy changed just now."))
            #expect(try await fixture.settle() == .finished([.copyLeftBehind(copy.name)]))
        case nil: #expect(Bool(false), "The recovery never ran.")
        }
        #expect(try fixture.read() == fixture.contents)
        #expect(try fixture.copies == ["FOOTAGE WORTH KEEPING"])
    }

    @Test func neverPlacesDamagedContents() async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let record = try interrupted(fixture, phase: .placing, originalSetAside: true), copy = try #require(record.copy)
        try fixture.drive.empty(copy.url)
        try Self.edit(record.stagedURL, "FOOTAGE WORTH KEEPING", keepingDate: true)
        await #expect(throws: EmptiedFileError.storage("Its saved contents are damaged.")) { try await fixture.settle() }
        // Synology may still have the copy's contents, so everything stays as it is.
        #expect(try fixture.siblings == [copy.name])
        #expect(fixture.store.state.active == record && fixture.workFolders.count == 1)
    }

    /// Each file is on record before it's moved. So the next cleanup finds its own file under the name, not a leftover, and still knows
    /// of the copy this one gave up on.
    @Test(arguments: [false, true], [false, true]) func finishesACleanupThatWasInterruptedItself(nameTaken: Bool, afterItsMove: Bool) async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        var record = try interrupted(fixture, phase: .placing, originalSetAside: true)
        let given = try #require(record.copy), folder = fixture.url.deletingLastPathComponent()
        try Self.edit(given.url, "edited")
        if nameTaken { try Data("someone else’s".utf8).write(to: fixture.url) }
        // The record can still be written, but the folder doesn't take the file.
        chmod(folder.path, 0o500)
        await #expect(throws: POSIXError.self) { try await fixture.settle() }
        chmod(folder.path, 0o700)
        record = try #require(fixture.store.state.active)
        let place = try #require(record.copy)
        #expect(place != given && record.replacedCopy == given && record.phase == .placing)
        #expect((place.url == fixture.url) == !nameTaken)
        #expect(try place.inode == FileIntegrity.identity(record.stagedURL).inode)
        if afterItsMove { try FileIntegrity.moveExclusively(record.stagedURL, place.url) }
        guard case .finished(let notes) = try await fixture.settle() else { return #expect(Bool(false), "It wasn’t finished.") }
        #expect(notes.last == .copyLeftBehind(given.name) && notes.count == (nameTaken ? 2 : 1))
        #expect(try fixture.read() == (nameTaken ? "someone else’s" : fixture.contents))
        #expect(try fixture.copies.sorted() == (nameTaken ? ["edited", fixture.contents] : ["edited"]))
        if nameTaken {
            guard case .nameTaken(let name) = notes[0] else { return #expect(Bool(false), "It didn’t say where the contents are.") }
            #expect(try String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8) == fixture.contents)
        }
        #expect(fixture.workFolders.isEmpty)
    }

    /// The contents are out of the work folder, but that wasn't written down yet. Many apps save by replacing the file.
    @Test(arguments: [false, true], [false, true]) func endsACleanupWhoseContentsWereChangedSince(nameTaken: Bool, removed: Bool) async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        var record = try interrupted(fixture, phase: .placing, copyPublished: false, originalSetAside: true)
        if nameTaken { try Data("someone else’s".utf8).write(to: fixture.url) }
        let place = nameTaken ? try #require(record.copy).url : fixture.url
        record.copy = try .init(path: place.path, inode: FileIntegrity.identity(record.stagedURL).inode)
        try fixture.store.save(record)
        try FileIntegrity.moveExclusively(record.stagedURL, place)
        if removed { try FileManager.default.removeItem(at: place) } else { try Data("new work".utf8).write(to: place, options: .atomic) }
        #expect(try await fixture.settle() == .finished(nameTaken ? [.nameTaken(place.lastPathComponent)] : []))
        if nameTaken {
            #expect(try fixture.read() == "someone else’s")
            #expect(try fixture.copies == (removed ? [] : ["new work"]))
        } else {
            #expect(try fixture.siblings == (removed ? [] : ["Reel.mov"]))
            if !removed { #expect(try fixture.read() == "new work") }
        }
        #expect(fixture.workFolders.isEmpty)
    }

    /// Without the work folder nothing says anymore whether it's the restored file. But it has the original's name.
    @Test func neverCallsTheFileItselfALeftover() async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        var record = try interrupted(fixture, phase: .placing, copyPublished: false, originalSetAside: true)
        record.copy?.path = fixture.url.path
        try fixture.store.save(record)
        try FileManager.default.removeItem(atPath: record.workFolder)
        try Data("new work".utf8).write(to: fixture.url)
        #expect(try await fixture.settle() == .undone([]))
        #expect(try fixture.read() == "new work")
        #expect(try fixture.siblings == ["Reel.mov"])
    }

    @Test func recognizesAFinishedRestore() async throws {
        for phase in [EmptiedFileRestore.Phase.placing, .placed] {
            let fixture = try Fixture(); defer { fixture.drive.remove() }
            _ = try interrupted(fixture, phase: phase, originalSetAside: true, copyPlaced: true)
            #expect(try await fixture.settle() == .finished([]))
            #expect(try fixture.read() == fixture.contents)
            #expect(try fixture.siblings == ["Reel.mov"])
            #expect(fixture.workFolders.isEmpty)
        }
    }

    @Test func leavesARestoredFileAloneThatWasMovedSince() async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        _ = try interrupted(fixture, phase: .placed, originalSetAside: true, copyPlaced: true)
        try FileManager.default.moveItem(at: fixture.url, to: fixture.drive.folder.appendingPathComponent("Moved.mov"))
        #expect(try await fixture.settle() == .finished([]))
        #expect(try fixture.siblings.isEmpty)
        #expect(fixture.workFolders.isEmpty)
    }

    @Test(arguments: [false, true]) func keepsTheContentsWhenAnotherFileTookTheName(copyWasEmptied: Bool) async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let copy = try #require(try interrupted(fixture, phase: .placing, originalSetAside: true).copy)
        if copyWasEmptied { try fixture.drive.empty(copy.url) }
        try Data("someone else’s".utf8).write(to: fixture.url)
        #expect(try await fixture.settle() == .finished([.nameTaken(fixture.sibling())]))
        #expect(try fixture.read() == "someone else’s")
        #expect(try fixture.copies == [fixture.contents])
        #expect(fixture.workFolders.isEmpty)
    }

    // MARK: - The old, empty file

    @Test(arguments: [false, true]) func keepsWhatAnAppSavedToTheOldFileBeforeACrash(folderMoved: Bool) async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let record = try interrupted(fixture, phase: .placed, originalSetAside: true, copyPlaced: true)
        try Data("new work".utf8).write(to: record.setAsideURL)
        let moved = fixture.drive.folder.appendingPathComponent("Moved")
        if folderMoved { try FileManager.default.moveItem(at: fixture.url.deletingLastPathComponent(), to: moved) }
        guard case .finished(let notes) = try await fixture.settle() else { return #expect(Bool(false), "It wasn’t finished.") }
        #expect(try String(contentsOf: folderMoved ? moved.appendingPathComponent("Reel.mov") : fixture.url, encoding: .utf8) == fixture.contents)
        #expect(try fixture.copies == ["new work"])
        #expect(try notes == [.savedMeanwhile(fixture.sibling())])
        #expect(fixture.workFolders.isEmpty)
    }

    /// The user has to learn about that file, also when the app that moved it there is gone right after.
    @Test func saysWhatAnAppSavedAlsoAfterACrashDuringTheCleanup() async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let record = try interrupted(fixture, phase: .placed, originalSetAside: true, copyPlaced: true)
        try Data("new work".utf8).write(to: record.setAsideURL)
        #expect(try await fixture.restorer.settle(record) == .finished([.savedMeanwhile(fixture.sibling())]))
        // Here the app quits before the service can say so. The next launch reads the record again.
        let reopened = try EmptiedFileStore(root: fixture.store.root)
        let next = EmptiedFileRestorer(catalog: fixture.drive.catalog, store: reopened, system: fixture.drive.system)
        #expect(try await next.settle(try #require(reopened.state.active)) == .finished([.savedMeanwhile(fixture.sibling())]))
        #expect(try fixture.copies == ["new work"])
    }

    /// A move that fails leaves the app's work where it was, and the next try finds it there.
    @Test func triesAgainToMoveWhatAnAppSaved() async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let record = try interrupted(fixture, phase: .placed, originalSetAside: true, copyPlaced: true), folder = fixture.url.deletingLastPathComponent().path
        try Data("new work".utf8).write(to: record.setAsideURL)
        chmod(folder, 0o500)
        await #expect(throws: POSIXError.self) { try await fixture.settle() }
        chmod(folder, 0o700)
        #expect(try String(contentsOf: record.setAsideURL, encoding: .utf8) == "new work")
        guard case .finished(let notes) = try await fixture.settle() else { return #expect(Bool(false), "It wasn’t finished.") }
        #expect(try notes == [.savedMeanwhile(fixture.sibling())])
        #expect(try fixture.copies == ["new work"])
    }

    /// An app that opened the empty file before the swap can save to it for as long as it stays open. This asks macOS itself.
    @Test(arguments: [false, true]) func keepsTheOldFileWhileAnAppCanSaveToIt(saves: Bool) async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let app = try FileHandle(forWritingTo: fixture.url)
        defer { try? app.close() }
        let record = try interrupted(fixture, phase: .placed, originalSetAside: true, copyPlaced: true)
        var system = fixture.drive.system
        system.isOpenForWriting = Self.isReallyOpenForWriting
        let restorer = EmptiedFileRestorer(catalog: fixture.drive.catalog, store: fixture.store, system: system)
        for _ in 0..<2 { #expect(try await fixture.settle(with: restorer) == .openElsewhere) }
        #expect(try fixture.read() == fixture.contents)
        #expect(FileManager.default.fileExists(atPath: record.setAsideURL.path) && fixture.store.state.active?.phase == .placed)
        if saves { try app.write(contentsOf: Data("new work".utf8)) }
        try app.close()
        guard case .finished(let notes) = try await fixture.settle(with: restorer) else { return #expect(Bool(false), "It wasn’t finished.") }
        #expect(try fixture.copies == (saves ? ["new work"] : []))
        #expect(try notes == (saves ? [.savedMeanwhile(fixture.sibling())] : []))
        #expect(try fixture.read() == fixture.contents)
        #expect(fixture.workFolders.isEmpty)
    }

    /// Not knowing whether an app has it open isn't a reason to delete it.
    @Test(arguments: [EmptiedFileRestore.Phase.published, .placed]) func deletesNothingWhenItCannotAskForWriters(_ phase: EmptiedFileRestore.Phase) async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let isPlaced = phase == .placed
        let record = try interrupted(fixture, phase: phase, originalSetAside: isPlaced, copyPlaced: isPlaced), before = try fixture.siblings
        fixture.drive.beforeDeletion = { _, _ in throw MonitoringError.blocked(reason: "No answer") }
        await #expect(throws: MonitoringError.self) { try await fixture.settle() }
        #expect(try fixture.siblings == before && fixture.store.state.active == record)
        #expect(FileManager.default.fileExists(atPath: record.setAsideURL.path) == isPlaced)
        fixture.drive.beforeDeletion = nil
        #expect(try await fixture.settle() == (isPlaced ? .finished([]) : .undone([])))
        #expect(try fixture.siblings == ["Reel.mov"])
        #expect(fixture.workFolders.isEmpty)
    }

    @Test func waitsForAFolderThatIsMissing() async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let record = try interrupted(fixture, phase: .placing, originalSetAside: true)
        let away = fixture.drive.root.appendingPathComponent("Away")
        try FileManager.default.moveItem(at: fixture.drive.folder, to: away)
        #expect(try await fixture.settle() == .folderMissing)
        #expect(fixture.store.state.active == record)
        try FileManager.default.moveItem(at: away, to: fixture.drive.folder)
        #expect(try await fixture.settle() == .finished([]))
        #expect(try fixture.read() == fixture.contents)
    }

    /// Nobody can tell then where the copy is, so the restore can't be forgotten yet.
    @Test func waitsForAFolderThatGoesMissingDuringTheCleanup() async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let file = try fixture.file(), record = try interrupted(fixture, phase: .published)
        let folder = fixture.drive.folder, away = fixture.drive.root.appendingPathComponent("Away")
        var system = fixture.drive.system
        let isOpenForWriting = system.isOpenForWriting
        system.isOpenForWriting = { path in
            let answer = try await isOpenForWriting(path)
            try FileManager.default.moveItem(at: folder, to: away)
            return answer
        }
        let restorer = EmptiedFileRestorer(catalog: fixture.drive.catalog, store: fixture.store, system: system)
        await #expect(throws: POSIXError(.ENOENT)) { try await fixture.settle(with: restorer) }
        #expect(fixture.store.state.active == record)
        #expect(try await fixture.settle() == .folderMissing)
        try FileManager.default.moveItem(at: away, to: folder)
        #expect(try await fixture.settle() == .undone([]))
        try fixture.expectUntouched(file)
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

    /// Another copy of this app can run on the same records. Neither may start, end, or overwrite the other's restore.
    @Test func twoAppsShareTheRecords() throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let file = try fixture.file(), folder = fixture.drive.folder.path
        let ours = fixture.store, theirs = try EmptiedFileStore(root: ours.root)
        var record = try theirs.begin(file, in: folder)
        #expect(ours.state.active == nil)
        #expect(throws: EmptiedFileError.storage("Another restore hasn’t finished yet.")) { try ours.begin(file, in: folder) }
        #expect(ours.state.active == record && fixture.workFolders == [URL(fileURLWithPath: record.workFolder).lastPathComponent])
        record.phase = .placing
        try theirs.save(record)
        try ours.update { $0.ignored = [file] }
        ours.removeLeftovers()
        #expect(try theirs.reload().active == record && theirs.state.ignored == [file])
        #expect(FileManager.default.fileExists(atPath: record.workFolder))
        // Finishing an earlier restore again doesn't end the one that began since.
        try theirs.finish(record)
        let next = try ours.begin(file, in: folder)
        try theirs.finish(record)
        #expect(try theirs.reload().active == next && ours.reload().active == next)
        #expect(FileManager.default.fileExists(atPath: next.workFolder))
    }

    /// Both read the file before they write it, so without a lock one of the changes would be lost.
    @Test func changesFromTwoAppsAreAllKept() async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let stores = [fixture.store, try EmptiedFileStore(root: fixture.store.root)]
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<40 { group.addTask { try stores[index % 2].update { $0.announced.insert("\(index)") } } }
            try await group.waitForAll()
        }
        #expect(try stores.map { try $0.reload().announced.count } == [40, 40])
    }

    @Test func removesLeftoverFoldersOnlyWhenNothingIsUnfinished() async throws {
        let fixture = try Fixture(); defer { fixture.drive.remove() }
        let record = try interrupted(fixture, phase: .placing, originalSetAside: true)
        fixture.store.removeLeftovers()
        #expect(FileManager.default.fileExists(atPath: record.stagedURL.path))
        #expect(try await fixture.settle() == .finished([]))
        let leftover = fixture.store.root.appendingPathComponent("Work/Old", isDirectory: true)
        try FileManager.default.createDirectory(at: leftover, withIntermediateDirectories: true)
        fixture.store.removeLeftovers()
        #expect(!FileManager.default.fileExists(atPath: leftover.path))
    }
}
