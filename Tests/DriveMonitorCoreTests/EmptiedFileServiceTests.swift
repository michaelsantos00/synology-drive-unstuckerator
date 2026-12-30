import Foundation
import Synchronization
import Testing
@testable import DriveMonitorCore

/// The limit is for a wait that never ends. Then the report names the test instead of the whole run being stopped.
@Suite(.timeLimit(.minutes(5))) struct EmptiedFileServiceTests {
    private final class Fixture: Sendable {
        let drive: SynologyStandIn
        let store: EmptiedFileStore
        let service: EmptiedFileService
        let access: RepairAccess
        private let events = Mutex<[ActivityEvent]>([])
        /// Nil while monitoring is paused.
        private let watched: Mutex<[String]?>
        private let duringCheck = Mutex<(@Sendable () async -> Void)?>(nil)

        init() async throws {
            let drive = try SynologyStandIn()
            self.drive = drive
            store = try EmptiedFileStore(root: drive.support.appendingPathComponent("EmptiedFiles"))
            access = RepairAccess(lockRoot: drive.support.appendingPathComponent("Locks"))
            watched = Mutex([drive.folder.path])
            let folders = FolderBox()
            service = EmptiedFileService(store: store, access: access, catalog: drive.catalog, system: drive.system) { await folders.read() }
            folders.read = { [weak self] in
                await self?.duringCheck.withLock { $0 }?()
                return self?.watched.withLock { $0 } ?? nil
            }
            await service.setHandlers(onActivity: { [weak self] event in self?.events.withLock { $0.append(event) } })
        }

        func watch(_ folders: [String]?) { watched.withLock { $0 = folders } }
        /// Runs in the middle of each check, which is when the service asks for the watched folders.
        func duringCheck(_ action: (@Sendable () async -> Void)?) { duringCheck.withLock { $0 = action } }
        var summaries: [String] { events.withLock { $0.map(\.summary) } }
        var details: [String] { events.withLock { $0.compactMap(\.details) } }
        func wait(_ seconds: TimeInterval) { drive.clock += seconds }

        /// Two looks a minute apart, which is what it takes to report a file.
        func find() async -> EmptiedFilesSnapshot {
            await service.check(searching: true)
            wait(60)
            await service.check()
            return await service.snapshot()
        }

        /// Waits until nothing is being restored or cleaned up anymore. The snapshot alone doesn't tell: the last cleanup changes it again.
        @discardableResult
        func settle(_ other: EmptiedFileService? = nil) async throws -> EmptiedFilesSnapshot {
            let service = other ?? service
            try await waitUntil { await !service.isBusy }
            return await service.snapshot()
        }
        func waitForUpload(in other: EmptiedFileService? = nil) async throws {
            let service = other ?? service
            try await waitUntil { await service.snapshot().step == .uploading }
        }

        /// The same app a second time, on the same records and locks.
        func secondApp() throws -> (service: EmptiedFileService, store: EmptiedFileStore) {
            let store = try EmptiedFileStore(root: store.root)
            let access = RepairAccess(lockRoot: drive.support.appendingPathComponent("Locks"))
            return (EmptiedFileService(store: store, access: access, catalog: drive.catalog, system: drive.system) { [folder = drive.folder.path] in [folder] }, store)
        }

        /// A restore that was interrupted right after it set the original aside, or before it touched anything.
        @discardableResult
        func interruptRestore(of path: String, originalSetAside: Bool = true) throws -> EmptiedFileRestore {
            var record = try store.begin(try #require(try drive.emptied(path)), in: drive.folder.path)
            try FileManager.default.copyItem(at: drive.shared(path), to: record.stagedURL)
            guard originalSetAside else { return record }
            record.digest = try FileIntegrity.sha256(record.stagedURL)
            record.phase = .placing
            try store.save(record)
            try FileIntegrity.moveExclusively(URL(fileURLWithPath: record.file.path), record.setAsideURL)
            return record
        }

        /// Fails instead of waiting forever for something that won't happen.
        func waitUntil(_ isDone: () async -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(30)
            while await !isDone() {
                try #require(ContinuousClock.now < deadline, "The restore never got this far.")
                // A loop without a pause can keep every core busy, and then the restore's low-priority work gets no turn.
                try await Task.sleep(for: .milliseconds(5))
            }
        }
    }

    private final class FolderBox: @unchecked Sendable { var read: @Sendable () async -> [String]? = { nil } }

    @Test func reportsAFileOnlyAfterItStayedEmpty() async throws {
        let fixture = try await Fixture(); defer { fixture.drive.remove() }
        let url = try fixture.drive.addEmptiedFile("Reel.mov", "footage")
        await fixture.service.check()
        #expect(await fixture.service.snapshot().files.isEmpty)
        fixture.wait(59)
        await fixture.service.check()
        #expect(await fixture.service.snapshot().files.isEmpty)
        fixture.wait(1)
        await fixture.service.check()
        let snapshot = await fixture.service.snapshot()
        #expect(snapshot.files.map(\.path) == [url.path])
        #expect(snapshot.problem == nil && snapshot.lastChecked != nil)
        #expect(fixture.summaries == ["“Reel.mov” is empty on this Mac, but not on the NAS."])
        // Told once, also after a restart.
        _ = await fixture.find()
        let again = EmptiedFileService(store: try EmptiedFileStore(root: fixture.store.root), access: fixture.access, catalog: fixture.drive.catalog,
                                       system: fixture.drive.system) { [folder = fixture.drive.folder.path] in [folder] }
        let repeated = Mutex(0)
        await again.setHandlers(onActivity: { _ in repeated.withLock { $0 += 1 } })
        await again.check()
        fixture.wait(60)
        await again.check()
        #expect(await again.snapshot().files.count == 1)
        #expect(repeated.withLock { $0 } == 0)
        #expect(fixture.summaries.count == 1)
    }

    @Test func reportsFilesFoundTogetherOnce() async throws {
        let fixture = try await Fixture(); defer { fixture.drive.remove() }
        for index in 1...12 { try fixture.drive.addEmptiedFile("Shots/\(index).mov", "shot \(index)") }
        let snapshot = await fixture.find()
        #expect(snapshot.files.map(\.filename).prefix(3) == ["1.mov", "2.mov", "3.mov"])
        #expect(fixture.summaries == ["12 files are empty on this Mac, but not on the NAS."])
    }

    /// macOS must agree that the file is uploaded and that it's the item Synology has contents for.
    @Test func asksMacOSBeforeReportingAFile() async throws {
        let fixture = try await Fixture(); defer { fixture.drive.remove() }
        try fixture.drive.addEmptiedFile("Reel.mov", "footage")
        let answers = Mutex<[EvaluationParseResult]>([
            .item(FileProviderItemState(isUploaded: false, isUploading: true, itemIdentifier: "101")),
            .item(FileProviderItemState(isUploaded: true, itemIdentifier: "999")), .missingItem, .incompatible(reason: "New format")])
        var system = fixture.drive.system
        system.evaluate = { _ in answers.withLock { $0.removeFirst() } }
        let folder = fixture.drive.folder.path
        let service = EmptiedFileService(store: fixture.store, access: fixture.access, catalog: fixture.drive.catalog, system: system) { [folder] }
        for _ in 0..<4 {
            await service.check(searching: true)
            fixture.wait(60)
            await service.check()
            #expect(await service.snapshot().files.isEmpty)
        }
        #expect(answers.withLock { $0.isEmpty })
    }

    @Test func dropsAFileThatHasContentsAgain() async throws {
        let fixture = try await Fixture(); defer { fixture.drive.remove() }
        let url = try fixture.drive.addEmptiedFile("Reel.mov", "footage")
        #expect(await fixture.find().files.count == 1)
        try Data("footage".utf8).write(to: url)
        await fixture.service.check()
        #expect(await fixture.service.snapshot().files.isEmpty)
    }

    @Test func looksOnlyInWatchedFoldersAndNotWhilePaused() async throws {
        let fixture = try await Fixture(); defer { fixture.drive.remove() }
        try fixture.drive.addEmptiedFile("Watched/Reel.mov", "footage")
        try fixture.drive.addEmptiedFile("Elsewhere/Other.mov", "other")
        fixture.watch(nil)
        #expect(await fixture.find().lastChecked == nil)
        let watched = fixture.drive.folder.appendingPathComponent("Watched").path
        fixture.watch([watched, watched + "/Inside"])
        #expect(await fixture.find().files.map(\.filename) == ["Reel.mov"])
        // Pausing keeps what is known; removing the folder doesn't.
        fixture.watch(nil)
        await fixture.service.check()
        #expect(await fixture.service.snapshot().files.count == 1)
        fixture.watch([])
        await fixture.service.check()
        #expect(await fixture.service.snapshot().files.isEmpty)
    }

    @Test func ignoresFoldersSynologySyncsItself() async throws {
        let fixture = try await Fixture(); defer { fixture.drive.remove() }
        try fixture.drive.addEmptiedFile("Reel.mov", "footage")
        var classic = fixture.drive.task
        classic.isOnDemand = false
        try fixture.drive.saveTasks([classic])
        #expect(await fixture.find().files.isEmpty)
    }

    @Test func saysWhenSynologysRecordsCannotBeRead() async throws {
        let fixture = try await Fixture(); defer { fixture.drive.remove() }
        try fixture.drive.addEmptiedFile("Reel.mov", "footage")
        #expect(await fixture.find().files.count == 1)
        try FileManager.default.removeItem(at: fixture.drive.data.appendingPathComponent("db/sys.sqlite"))
        await fixture.service.check()
        let snapshot = await fixture.service.snapshot()
        #expect(snapshot.problem == SynologyCatalogError.missing.localizedDescription)
        // Not knowing isn't the same as fine.
        #expect(snapshot.files.count == 1)
        try fixture.drive.saveTasks([fixture.drive.task])
        await fixture.service.check()
        #expect(await fixture.service.snapshot().problem == nil)
    }

    /// Synology Drive takes a folder away while it restarts. What is known about its files, and what was chosen, still stands.
    @Test func aFolderThatIsAwayKeepsItsFilesAndChoices() async throws {
        let fixture = try await Fixture(); defer { fixture.drive.remove() }
        for name in ["Away/Shown.mov", "Away/Ignored.mov", "Here/Other.mov"] { try fixture.drive.addEmptiedFile(name, name) }
        let folder = fixture.drive.folder, away = folder.appendingPathComponent("Away"), aside = fixture.drive.root.appendingPathComponent("Aside")
        fixture.watch([away.path])
        let found = await fixture.find().files
        #expect(found.map(\.filename) == ["Ignored.mov", "Shown.mov"])
        try await fixture.service.setIgnored(true, ids: [found[0].id])
        fixture.watch([away.path, folder.appendingPathComponent("Here").path])
        let checked = await fixture.service.snapshot().lastChecked
        // Out of the app's reach, not removed: Synology's records still have the files.
        fixture.drive.isPassingChangesOn = false
        try FileManager.default.moveItem(at: away, to: aside)
        var snapshot = await fixture.find()
        #expect(snapshot.files.map(\.filename) == ["Shown.mov", "Other.mov"] && snapshot.ignored.map(\.filename) == ["Ignored.mov"])
        #expect(snapshot.problem == "“Away” can’t be read right now, so it isn’t checked for empty files.")
        #expect(snapshot.lastChecked == checked)
        try FileManager.default.moveItem(at: aside, to: away)
        snapshot = await fixture.find()
        #expect(snapshot.files.map(\.filename) == ["Shown.mov", "Other.mov"])
        #expect(snapshot.ignored.map(\.filename) == ["Ignored.mov"])
        #expect(snapshot.problem == nil)
        #expect(snapshot.lastChecked != checked)
        // Each file was announced once.
        #expect(fixture.summaries == ["2 files are empty on this Mac, but not on the NAS.", "“Other.mov” is empty on this Mac, but not on the NAS."])
    }

    @Test func aFolderThatCannotBeListedIsNotReportedAsFine() async throws {
        let fixture = try await Fixture(); defer { fixture.drive.remove() }
        let locked = fixture.drive.folder.appendingPathComponent("Locked")
        try fixture.drive.addEmptiedFile("Locked/Reel.mov", "footage")
        fixture.watch([locked.path])
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path) }
        let snapshot = await fixture.find()
        #expect(snapshot.problem != nil && snapshot.lastChecked == nil)
    }

    /// One folder without permission must not hide its files, nor stop the check of everything else.
    @Test func aFolderInsideThatCannotBeReadIsReportedAndKeepsItsFilesAndChoices() async throws {
        let fixture = try await Fixture(); defer { fixture.drive.remove() }
        for name in ["Work/Inside/Shown.mov", "Work/Inside/Ignored.mov"] { try fixture.drive.addEmptiedFile(name, name) }
        let found = await fixture.find().files, inside = fixture.drive.folder.appendingPathComponent("Work/Inside").path
        #expect(found.map(\.filename) == ["Ignored.mov", "Shown.mov"])
        try await fixture.service.setIgnored(true, ids: [found[0].id])
        let checked = await fixture.service.snapshot().lastChecked, other = try fixture.drive.addFile("Other.mov", "other")
        chmod(inside, 0)
        defer { chmod(inside, 0o700) }
        // Synology keeps its records. The stand-in would drop what it can't list.
        fixture.drive.isPassingChangesOn = false
        // Before any search, and after one.
        for isSearch in [false, true, false] {
            fixture.wait(60)
            await fixture.service.check(searching: isSearch)
            let snapshot = await fixture.service.snapshot()
            #expect(snapshot.problem == "“Inside” can’t be read right now, so it isn’t checked for empty files.")
            #expect(snapshot.files.map(\.filename) == ["Shown.mov"] && snapshot.ignored.map(\.filename) == ["Ignored.mov"])
            #expect(snapshot.lastChecked == checked)
        }
        // It can stay like this for good, so the whole folder isn't searched more often because of it.
        try fixture.drive.empty(other)
        for (wait, names) in [(3000, ["Shown.mov"]), (600, ["Other.mov", "Shown.mov"])] {
            fixture.wait(TimeInterval(wait))
            await fixture.service.check()
            fixture.wait(60)
            await fixture.service.check()
            #expect(await fixture.service.snapshot().files.map(\.filename) == names)
        }
        chmod(inside, 0o700)
        let snapshot = await fixture.find()
        #expect(snapshot.problem == nil && snapshot.lastChecked != checked)
        #expect(snapshot.files.map(\.filename) == ["Other.mov", "Shown.mov"] && snapshot.ignored.map(\.filename) == ["Ignored.mov"])
        #expect(fixture.summaries == ["2 files are empty on this Mac, but not on the NAS.", "“Other.mov” is empty on this Mac, but not on the NAS."])
    }

    @Test func saysHowManyFoldersCannotBeRead() async throws {
        let fixture = try await Fixture(); defer { fixture.drive.remove() }
        let folders = ["A", "B", "C"].map { fixture.drive.folder.appendingPathComponent($0).path }
        try fixture.drive.addEmptiedFile("C/Reel.mov", "footage")
        fixture.watch(folders)
        #expect(await fixture.find().problem == "“A” and another folder can’t be read right now, so they aren’t checked for empty files.")
        chmod(folders[2], 0)
        defer { chmod(folders[2], 0o700) }
        #expect(await fixture.find().problem == "“A” and 2 other folders can’t be read right now, so they aren’t checked for empty files.")
        // Folders that aren't watched anymore aren't mentioned.
        fixture.watch([folders[2]])
        await fixture.service.check()
        #expect(await fixture.service.snapshot().problem == "“C” can’t be read right now, so it isn’t checked for empty files.")
    }

    /// The file's own folder can't be looked at either then, but it's the outer one that needs attention.
    @Test func namesOnlyTheOutermostFolderThatCannotBeRead() async throws {
        let fixture = try await Fixture(); defer { fixture.drive.remove() }
        try fixture.drive.addEmptiedFile("Outer/Inner/Reel.mov", "footage")
        #expect(await fixture.find().files.count == 1)
        let outer = fixture.drive.folder.appendingPathComponent("Outer").path
        chmod(outer, 0)
        defer { chmod(outer, 0o700) }
        let snapshot = await fixture.find()
        #expect(snapshot.problem == "“Outer” can’t be read right now, so it isn’t checked for empty files.")
        #expect(snapshot.files.count == 1)
    }

    @Test func aSearchAskedForDuringACheckStillRuns() async throws {
        let fixture = try await Fixture(); defer { fixture.drive.remove() }
        try fixture.drive.addEmptiedFile("A.mov", "first")
        #expect(await fixture.find().files.count == 1)
        try fixture.drive.addEmptiedFile("B.mov", "second")
        let service = fixture.service
        fixture.duringCheck { await service.searchNow() }
        await service.check()
        fixture.duringCheck(nil)
        await service.check()
        fixture.wait(60)
        await service.check()
        #expect(await service.snapshot().files.map(\.filename) == ["A.mov", "B.mov"])
    }

    @Test func searchesHourlyAndOnRequest() async throws {
        let fixture = try await Fixture(); defer { fixture.drive.remove() }
        #expect(await fixture.find().files.isEmpty)
        try fixture.drive.addEmptiedFile("Reel.mov", "footage")
        fixture.wait(3000)
        await fixture.service.check()
        fixture.wait(60)
        await fixture.service.check()
        #expect(await fixture.service.snapshot().files.isEmpty)
        fixture.wait(600)
        await fixture.service.check()
        fixture.wait(60)
        await fixture.service.check()
        #expect(await fixture.service.snapshot().files.count == 1)
    }

    @Test func ignoringAFileLastsUntilItsContentsChange() async throws {
        let fixture = try await Fixture(); defer { fixture.drive.remove() }
        let url = try fixture.drive.addEmptiedFile("Reel.mov", "footage")
        let id = try #require(await fixture.find().files.first?.id)
        try await fixture.service.setIgnored(true, ids: [id])
        var snapshot = await fixture.find()
        #expect(snapshot.files.isEmpty && snapshot.ignored.map(\.id) == [id])
        try await fixture.service.setIgnored(false, ids: [id])
        snapshot = await fixture.service.snapshot()
        #expect(snapshot.files.map(\.id) == [id] && snapshot.ignored.isEmpty)
        try await fixture.service.setIgnored(true, ids: [id])
        // It gets contents, and later macOS empties it again.
        try FileManager.default.removeItem(at: url)
        try fixture.drive.addFile("Reel.mov", "a new cut")
        #expect(await fixture.find().ignored.isEmpty)
        #expect(fixture.store.state.ignored.isEmpty)
        try fixture.drive.empty(url)
        #expect(await fixture.find().files.map(\.path) == [url.path])
        #expect(fixture.summaries.count == 2)
    }

    @Test func restoresFilesOneAfterAnother() async throws {
        let fixture = try await Fixture(); defer { fixture.drive.remove() }
        let urls = try (1...3).map { try fixture.drive.addEmptiedFile("Shots/\($0).mov", "shot \($0)") }
        let ids = await fixture.find().files.map(\.id)
        let running = Mutex<Set<String>>([]), most = Mutex(0), steps = Mutex<Set<String>>([])
        await fixture.service.setHandlers(onSnapshot: { snapshot in
            guard let id = snapshot.activeID else { return }
            running.withLock { _ = $0.insert(id) }
            most.withLock { $0 = max($0, snapshot.queued.count + 1) }
            if let step = snapshot.step { steps.withLock { _ = $0.insert("\(step)") } }
        })
        await fixture.service.restore(ids + ids)
        let snapshot = try await fixture.settle()
        #expect(snapshot.files.isEmpty && snapshot.failures.isEmpty)
        #expect(running.withLock { $0 } == Set(ids) && most.withLock { $0 } == 3)
        #expect(steps.withLock { $0.contains("uploading") && $0.contains("confirming") })
        for (index, url) in urls.enumerated() { #expect(try String(contentsOf: url, encoding: .utf8) == "shot \(index + 1)") }
        #expect(await fixture.find().files.isEmpty)
    }

    @Test func aFailureIsShownAndTheNextFileStillRuns() async throws {
        let fixture = try await Fixture(); defer { fixture.drive.remove() }
        let missing = try fixture.drive.addEmptiedFile("A.mov", "only here once")
        try FileManager.default.removeItem(at: fixture.drive.shared("A.mov"))
        let other = try fixture.drive.addEmptiedFile("B.mov", "still on the share")
        let files = await fixture.find().files
        await fixture.service.restore(files.map(\.id))
        var snapshot = try await fixture.settle()
        #expect(snapshot.files.map(\.path) == [missing.path])
        #expect(snapshot.failures == [files[0].id: EmptiedFileError.noSource(share: "Work").localizedDescription])
        #expect(try String(contentsOf: other, encoding: .utf8) == "still on the share")
        #expect(fixture.summaries.suffix(2) == ["“A.mov” couldn’t be restored.", "Restored “B.mov”."])
        // Then the user picks a copy.
        let chosen = fixture.drive.root.appendingPathComponent("Backup.mov")
        try Data("only here once".utf8).write(to: chosen)
        await fixture.service.restore([files[0].id], from: chosen)
        snapshot = try await fixture.settle()
        #expect(snapshot.files.isEmpty && snapshot.failures.isEmpty)
        #expect(try String(contentsOf: missing, encoding: .utf8) == "only here once")
    }

    @Test func cancellingStopsTheActiveFileAndTheQueue() async throws {
        let fixture = try await Fixture(); defer { fixture.drive.remove() }
        for name in ["A.mov", "B.mov"] { try fixture.drive.addEmptiedFile(name, name) }
        let ids = await fixture.find().files.map(\.id)
        fixture.drive.holdUploads()
        await fixture.service.restore(ids)
        try await fixture.waitForUpload()
        await fixture.service.cancel()
        let snapshot = try await fixture.settle()
        #expect(snapshot.files.count == 2 && snapshot.failures.isEmpty)
        #expect(fixture.drive.names == ["A.mov", "B.mov"])
        #expect(fixture.summaries.count == 1)
    }

    @Test func ignoringAFileStopsItsRestore() async throws {
        let fixture = try await Fixture(); defer { fixture.drive.remove() }
        for name in ["A.mov", "B.mov"] { try fixture.drive.addEmptiedFile(name, name) }
        let ids = await fixture.find().files.map(\.id)
        fixture.drive.holdUploads()
        await fixture.service.restore(ids)
        try await fixture.waitForUpload()
        try await fixture.service.setIgnored(true, ids: ids)
        let snapshot = try await fixture.settle()
        #expect(snapshot.files.isEmpty && snapshot.ignored.count == 2 && snapshot.failures.isEmpty)
        #expect(fixture.drive.names == ["A.mov", "B.mov"])
    }

    @Test func skipsAQueuedFileThatHasItsContentsAgain() async throws {
        let fixture = try await Fixture(); defer { fixture.drive.remove() }
        for name in ["A.mov", "B.mov"] { try fixture.drive.addEmptiedFile(name, name) }
        let other = fixture.drive.folder.appendingPathComponent("B.mov")
        let ids = await fixture.find().files.map(\.id)
        fixture.drive.holdUploads()
        await fixture.service.restore(ids)
        try await fixture.waitForUpload()
        try Data("B.mov".utf8).write(to: other)
        let before = LocalFileState(other.path)
        await fixture.service.check()
        fixture.drive.releaseUploads()
        await fixture.service.cancel([ids[0]])
        let snapshot = try await fixture.settle()
        #expect(snapshot.files.map(\.id) == [ids[0]] && snapshot.failures.isEmpty)
        #expect(before != nil && LocalFileState(other.path) == before)
        #expect(fixture.summaries.count == 1)
    }

    /// The upload repairs use the same lock, so two operations can never work on one file.
    @Test func doesNotRestoreAFileAnotherRepairIsUsing() async throws {
        let fixture = try await Fixture(); defer { fixture.drive.remove() }
        let url = try fixture.drive.addEmptiedFile("Reel.mov", "footage")
        let id = try #require(await fixture.find().files.first?.id)
        try await fixture.access.withAccess(to: url.path) {
            await fixture.service.restore([id])
            let snapshot = try await fixture.settle()
            #expect(snapshot.failures == [id: RepairAccessError.busy.localizedDescription])
        }
        await fixture.service.restore([id])
        #expect(try await fixture.settle().files.isEmpty)
    }

    @Test func quittingRemovesTheUnfinishedCopy() async throws {
        let fixture = try await Fixture(); defer { fixture.drive.remove() }
        try fixture.drive.addEmptiedFile("Reel.mov", "footage")
        let id = try #require(await fixture.find().files.first?.id)
        fixture.drive.holdUploads()
        await fixture.service.restore([id])
        try await fixture.waitForUpload()
        await fixture.service.shutdown()
        #expect(fixture.drive.names == ["Reel.mov"])
        #expect(fixture.store.state.active == nil)
        // Nothing starts again after that.
        await fixture.service.restore([id])
        #expect(await fixture.service.snapshot().activeID == nil)
    }

    /// The file is as empty as before, so this must not read like a finished restore.
    @Test func undoesARestoreInterruptedBeforeTheSwap() async throws {
        let fixture = try await Fixture(); defer { fixture.drive.remove() }
        try fixture.drive.addEmptiedFile("Reel.mov", "footage")
        let events = Mutex<[ActivityEvent]>([])
        await fixture.service.setHandlers(onActivity: { event in events.withLock { $0.append(event) } })
        try fixture.interruptRestore(of: "Reel.mov", originalSetAside: false)
        await fixture.service.check()
        #expect(fixture.drive.names == ["Reel.mov"] && fixture.store.state.active == nil)
        #expect(events.withLock { $0.map(\.kind) } == [.requeueFailed])
        #expect(events.withLock { $0.map(\.summary) } == ["An interrupted restore of “Reel.mov” was undone."])
        #expect(await fixture.find().files.map(\.filename) == ["Reel.mov"])
    }

    /// The file isn't in its folder until this works, so the user has to know.
    @Test func saysThatAnInterruptedRestoreCannotBeFinishedYet() async throws {
        let fixture = try await Fixture(); defer { fixture.drive.remove() }
        let url = try fixture.drive.addEmptiedFile("Client/Reel.mov", "footage"), folder = url.deletingLastPathComponent().path
        try fixture.interruptRestore(of: "Client/Reel.mov")
        chmod(folder, 0o500)
        defer { chmod(folder, 0o700) }
        for _ in 0..<3 {
            await fixture.service.check()
            let unfinished = await fixture.service.snapshot().unfinished
            #expect(unfinished?.hasPrefix("The restore of “Reel.mov” couldn’t be finished yet. It’s tried again every minute. ") == true)
        }
        // Every try stays visible, but only the first goes into the history.
        #expect(fixture.summaries == ["The restore of “Reel.mov” couldn’t be finished yet."])
        chmod(folder, 0o700)
        let away = fixture.drive.root.appendingPathComponent("Away")
        try FileManager.default.moveItem(at: fixture.drive.folder, to: away)
        await fixture.service.check()
        #expect(await fixture.service.snapshot().unfinished == "The restore of “Reel.mov” will be finished when “Drive” is available again.")
        try FileManager.default.moveItem(at: away, to: fixture.drive.folder)
        await fixture.service.check()
        #expect(await fixture.service.snapshot().unfinished == nil)
        #expect(try String(contentsOf: url, encoding: .utf8) == "footage")
        #expect(fixture.summaries == ["The restore of “Reel.mov” couldn’t be finished yet.", "Finished restoring “Reel.mov” after an interruption."])
    }

    @Test func finishesAnInterruptedRestoreAtTheNextLaunch() async throws {
        let fixture = try await Fixture(); defer { fixture.drive.remove() }
        let url = try fixture.drive.addEmptiedFile("Reel.mov", "footage")
        let record = try fixture.interruptRestore(of: "Reel.mov")
        // The folder is offline at first. The record waits for it without filling the history.
        let away = fixture.drive.root.appendingPathComponent("Away")
        try FileManager.default.moveItem(at: fixture.drive.folder, to: away)
        await fixture.service.check()
        await fixture.service.check()
        #expect(fixture.summaries.isEmpty && fixture.store.state.active == record)
        try FileManager.default.moveItem(at: away, to: fixture.drive.folder)
        await fixture.service.check()
        #expect(try String(contentsOf: url, encoding: .utf8) == "footage")
        #expect(fixture.summaries == ["Finished restoring “Reel.mov” after an interruption."])
        #expect(fixture.store.state.active == nil)
    }

    // MARK: - Cleaning up

    /// This moves and deletes files too, so it needs the same lock as everything else that does.
    @Test func doesNotFinishARestoreWhileSomethingElseUsesItsFile() async throws {
        let fixture = try await Fixture(); defer { fixture.drive.remove() }
        let url = try fixture.drive.addEmptiedFile("Reel.mov", "footage"), record = try fixture.interruptRestore(of: "Reel.mov")
        try await fixture.access.withAccess(to: url.path) {
            for _ in 0..<2 {
                await fixture.service.check()
                #expect(await fixture.service.snapshot().unfinished == "The restore of “Reel.mov” will be finished when nothing else is working on that file.")
            }
            #expect(fixture.drive.names.isEmpty && fixture.store.state.active == record && fixture.summaries.isEmpty)
        }
        await fixture.service.check()
        #expect(await fixture.service.snapshot().unfinished == nil)
        #expect(try String(contentsOf: url, encoding: .utf8) == "footage")
        #expect(fixture.summaries == ["Finished restoring “Reel.mov” after an interruption."])
    }

    /// Another copy of this app can crash after this one restored something else.
    @Test func tellsHowARestoreEndedThatItDidNotStart() async throws {
        let fixture = try await Fixture(); defer { fixture.drive.remove() }
        try fixture.drive.addEmptiedFile("A.mov", "first")
        try fixture.drive.addEmptiedFile("B.mov", "second")
        let ids = await fixture.find().files.map(\.id)
        await fixture.service.restore([ids[0]])
        try await fixture.settle()
        try fixture.interruptRestore(of: "B.mov")
        await fixture.service.check()
        #expect(fixture.summaries.dropFirst() == ["Restored “A.mov”.", "Finished restoring “B.mov” after an interruption."])
        #expect(await fixture.service.snapshot().files.isEmpty)
    }

    /// Otherwise the file stays missing until the next launch.
    @Test func quittingWaitsForARunningCleanup() async throws {
        let fixture = try await Fixture(); defer { fixture.drive.remove() }
        let url = try fixture.drive.addEmptiedFile("Reel.mov", "footage"), service = fixture.service
        try fixture.interruptRestore(of: "Reel.mov")
        let (running, signal) = AsyncStream.makeStream(of: Void.self)
        fixture.drive.beforeDeletion = { _, _ in
            signal.finish()
            Thread.sleep(forTimeInterval: 0.2)
        }
        let check = Task { await service.check() }
        for await _ in running {}
        await service.shutdown()
        #expect(fixture.store.state.active == nil && fixture.summaries == ["Finished restoring “Reel.mov” after an interruption."])
        #expect(try String(contentsOf: url, encoding: .utf8) == "footage")
        await check.value
    }

    /// Nothing else would tell which file the others are waiting for.
    @Test func theOthersWaitUntilAnAppClosesTheOldFile() async throws {
        let fixture = try await Fixture(); defer { fixture.drive.remove() }
        let first = try fixture.drive.addEmptiedFile("A.mov", "first"), second = try fixture.drive.addEmptiedFile("B.mov", "second")
        let ids = await fixture.find().files.map(\.id), store = fixture.store
        // An app opened it right before the swap.
        fixture.drive.beforeCheck = { drive, path in
            guard path == first.path, let old = store.state.active?.setAsideURL else { return }
            drive.beforeCheck = nil
            drive.openInAnApp(old)
        }
        await fixture.service.restore(ids)
        var snapshot = try await fixture.settle()
        for _ in 0..<2 {
            #expect(snapshot.unfinished?.hasPrefix("“A.mov” is restored, but an app still has the old, empty version open.") == true)
            #expect(snapshot.files.map(\.id) == [ids[1]] && snapshot.queued == [ids[1]] && snapshot.failures.isEmpty)
            #expect(fixture.summaries.dropFirst() == ["Restored “A.mov”.", "An app still has the old, empty “A.mov” open."])
            await fixture.service.check()
            snapshot = await fixture.service.snapshot()
        }
        #expect(try String(contentsOf: first, encoding: .utf8) == "first")
        // The app saves and closes it.
        try Data("new work".utf8).write(to: try #require(store.state.active).setAsideURL)
        fixture.drive.closeInAllApps()
        await fixture.service.check()
        snapshot = try await fixture.settle()
        #expect(snapshot.files.isEmpty && snapshot.unfinished == nil)
        #expect(try String(contentsOf: first, encoding: .utf8) == "first")
        #expect(try String(contentsOf: second, encoding: .utf8) == "second")
        #expect(fixture.summaries.dropFirst(3) == ["An app saved to “A.mov” during its restore.", "Restored “B.mov”."])
        let saved = try #require(fixture.drive.names.first { $0.contains(".__requeued-") })
        #expect(try String(contentsOf: fixture.drive.folder.appendingPathComponent(saved), encoding: .utf8) == "new work")
        #expect(fixture.details.contains { $0.contains("What the app saved is beside it, in “\(saved)”.") })
    }

    /// Between the two, a crash would lose the result.
    @Test(arguments: [false, true]) func savesTheResultBeforeItForgetsTheRestore(wasInterrupted: Bool) async throws {
        let fixture = try await Fixture(); defer { fixture.drive.remove() }
        try fixture.drive.addEmptiedFile("Reel.mov", "footage")
        let id = try #require(await fixture.find().files.first?.id), store = fixture.store
        let wasOnRecord = Mutex<[Bool]>([])
        await fixture.service.setHandlers(saveActivity: { _ in wasOnRecord.withLock { $0.append(store.state.active != nil) } })
        if wasInterrupted {
            try fixture.interruptRestore(of: "Reel.mov")
            await fixture.service.check()
        } else {
            await fixture.service.restore([id])
            try await fixture.settle()
        }
        #expect(wasOnRecord.withLock { $0 } == [true])
        #expect(store.state.active == nil)
    }

    /// Shows and saves events like the app does. The disk can be full, which is also when macOS clears files.
    private final class History: Sendable {
        let isFull: Mutex<Bool>
        private let events = Mutex<(shown: [String], saved: [String])>(([], []))

        init(isFull: Bool) { self.isFull = Mutex(isFull) }
        var shown: [String] { events.withLock { $0.shown } }
        var saved: [String] { events.withLock { $0.saved } }
        static let failure = CocoaError(.fileWriteOutOfSpace)

        func connect(to service: EmptiedFileService) async {
            await service.setHandlers(onActivity: { [self] event in events.withLock { $0.shown.append(event.summary) } }, saveActivity: { [self] event in
                guard !isFull.withLock({ $0 }) else { throw Self.failure }
                events.withLock { $0.saved.append(event.summary) }
            })
        }
    }

    /// Without its record, nothing would say anymore what happened to the file, or where something is that the user has to look at.
    @Test(arguments: [false, true]) func keepsARestoreOnRecordUntilTheHistoryHasItsResult(isBack: Bool) async throws {
        let fixture = try await Fixture(); defer { fixture.drive.remove() }
        try fixture.drive.addEmptiedFile("Reel.mov", "footage")
        try fixture.interruptRestore(of: "Reel.mov", originalSetAside: isBack)
        let history = History(isFull: true)
        await history.connect(to: fixture.service)
        let result = isBack ? "Finished restoring “Reel.mov” after an interruption." : "An interrupted restore of “Reel.mov” was undone."
        let problem = isBack ? "“Reel.mov” is restored, but the cleanup isn’t finished yet." : "The restore of “Reel.mov” couldn’t be finished yet."
        for _ in 0..<3 {
            await fixture.service.check()
            #expect(await fixture.service.snapshot().unfinished == "\(problem) It’s tried again every minute. \(History.failure.localizedDescription)")
            #expect(fixture.store.state.active != nil && history.saved.isEmpty)
        }
        // Each is shown once, and saved once that works.
        #expect(history.shown == [result, problem])
        history.isFull.withLock { $0 = false }
        await fixture.service.check()
        #expect(await fixture.service.snapshot().unfinished == nil && fixture.store.state.active == nil)
        await fixture.service.check()
        #expect(history.shown == [result, problem] && history.saved == [result, problem])
    }

    @Test func tellsTheResultAgainWhenTheAppQuitBeforeTheHistoryHadIt() async throws {
        let fixture = try await Fixture(); defer { fixture.drive.remove() }
        let url = try fixture.drive.addEmptiedFile("Reel.mov", "footage"), lost = History(isFull: true), history = History(isFull: false)
        try Data("new work".utf8).write(to: try fixture.interruptRestore(of: "Reel.mov").setAsideURL)
        await lost.connect(to: fixture.service)
        await fixture.service.check()
        await fixture.service.shutdown()
        let next = try fixture.secondApp()
        await history.connect(to: next.service)
        await next.service.check()
        #expect(history.saved == ["Finished restoring “Reel.mov” after an interruption.", "An app saved to “Reel.mov” during its restore."])
        #expect(lost.saved.isEmpty && next.store.state.active == nil)
        #expect(try String(contentsOf: url, encoding: .utf8) == "footage")
    }

    @Test func savesAnAnnouncementAsSoonAsThatWorks() async throws {
        let fixture = try await Fixture(); defer { fixture.drive.remove() }
        try fixture.drive.addEmptiedFile("Reel.mov", "footage")
        let history = History(isFull: true)
        await history.connect(to: fixture.service)
        #expect(await fixture.find().files.count == 1)
        let announcement = ["“Reel.mov” is empty on this Mac, but not on the NAS."]
        #expect(history.shown == announcement && history.saved.isEmpty)
        history.isFull.withLock { $0 = false }
        for _ in 0..<2 { await fixture.service.check() }
        #expect(history.shown == announcement && history.saved == announcement)
    }

    /// A check can still be saving an earlier event when a restore ends. Then both save it, and neither may drop what the other added.
    @Test func losesNoEventWhenTwoAreSavedAtOnce() async throws {
        let fixture = try await Fixture(); defer { fixture.drive.remove() }
        try fixture.drive.addEmptiedFile("Reel.mov", "footage")
        try FileManager.default.removeItem(at: fixture.drive.shared("Reel.mov"))
        let service = fixture.service, calls = Mutex(0), saved = Mutex<[String]>([]), check = Mutex<Task<Void, Never>?>(nil)
        let (checkGoesOn, release) = AsyncStream.makeStream(of: Void.self)
        await service.setHandlers(saveActivity: { event in
            switch calls.withLock({ $0 += 1; return $0 }) {
            case 1: throw History.failure
            case 2:
                // The check tries the announcement again, and that takes long.
                for await _ in checkGoesOn {}
            case 4:
                // Meanwhile the restore saved it too, and has come to its own event. That one fails after the check is through.
                release.finish()
                await check.withLock { $0 }?.value
                throw History.failure
            default: break
            }
            saved.withLock { $0.append(event.summary) }
        })
        let id = try #require(await fixture.find().files.first?.id)
        check.withLock { $0 = Task { await service.check() } }
        try await fixture.waitUntil { calls.withLock { $0 } == 2 }
        await service.restore([id])
        try await fixture.settle()
        #expect(calls.withLock { $0 } == 4 && saved.withLock { Set($0) } == ["“Reel.mov” is empty on this Mac, but not on the NAS."])
        await service.check()
        #expect(calls.withLock { $0 } == 5 && saved.withLock { $0.last } == "“Reel.mov” couldn’t be restored.")
    }

    /// It's tried again every minute, for as long as that takes.
    @Test(arguments: [false, true]) func tellsAResultOnceAlthoughTheRestoreCannotBeForgottenYet(isBack: Bool) async throws {
        let fixture = try await Fixture(); defer { fixture.drive.remove() }
        try fixture.drive.addEmptiedFile("Reel.mov", "footage")
        try fixture.interruptRestore(of: "Reel.mov", originalSetAside: isBack)
        let events = Mutex<[ActivityEvent]>([]), root = fixture.store.root.path
        await fixture.service.setHandlers(onActivity: { event in
            // From here on the record can't be changed.
            chmod(root, 0o500)
            events.withLock { $0.append(event) }
        })
        defer { chmod(root, 0o700) }
        let problem = isBack ? "“Reel.mov” is restored, but the cleanup isn’t finished yet." : "The restore of “Reel.mov” couldn’t be finished yet."
        for _ in 0..<3 {
            await fixture.service.check()
            #expect(await fixture.service.snapshot().unfinished?.hasPrefix(problem + " It’s tried again every minute. ") == true)
        }
        chmod(root, 0o700)
        await fixture.service.check()
        #expect(await fixture.service.snapshot().unfinished == nil && fixture.store.state.active == nil)
        let result = isBack ? "Finished restoring “Reel.mov” after an interruption." : "An interrupted restore of “Reel.mov” was undone."
        #expect(events.withLock { $0.map(\.summary) } == [result, problem])
        #expect(events.withLock { $0.map(\.kind) } == (isBack ? [.recovery, .findingDetected] : [.requeueFailed, .requeueFailed]))
    }

    /// Later on, the user still learns why the restore failed, not only that it was undone.
    @Test func remembersWhyARestoreFailedUntilItIsCleanedUp() async throws {
        let fixture = try await Fixture(); defer { fixture.drive.remove() }
        try fixture.drive.addEmptiedFile("Reel.mov", "footage")
        let id = try #require(await fixture.find().files.first?.id)
        fixture.drive.checksUntilUploaded = .max
        fixture.drive.beforeDeletion = { _, _ in throw MonitoringError.blocked(reason: "No answer") }
        await fixture.service.restore([id])
        var snapshot = try await fixture.settle()
        #expect(snapshot.unfinished?.hasPrefix("The restore of “Reel.mov” couldn’t be finished yet.") == true && snapshot.failures.isEmpty)
        fixture.drive.beforeDeletion = nil
        await fixture.service.check()
        snapshot = await fixture.service.snapshot()
        let reason = EmptiedFileError.timedOut("Synology Drive didn’t finish uploading the new copy.").localizedDescription
        #expect(snapshot.failures == [id: reason] && snapshot.unfinished == nil)
        #expect(fixture.summaries.dropFirst() == ["The restore of “Reel.mov” couldn’t be finished yet.", "“Reel.mov” couldn’t be restored."])
        #expect(fixture.details.last?.hasSuffix(reason) == true)
        #expect(fixture.drive.names == ["Reel.mov"])
    }

    /// Whatever goes wrong at that moment, the user wanted it to stop.
    @Test func aCanceledRestoreIsNotReportedAsFailed() async throws {
        let fixture = try await Fixture(); defer { fixture.drive.remove() }
        try fixture.drive.addEmptiedFile("Reel.mov", "footage")
        let id = try #require(await fixture.find().files.first?.id)
        fixture.drive.beforeSwap = { _ in
            withUnsafeCurrentTask { $0?.cancel() }
            throw MonitoringError.blocked(reason: "No answer")
        }
        await fixture.service.restore([id])
        let snapshot = try await fixture.settle()
        #expect(snapshot.files.map(\.id) == [id] && snapshot.failures.isEmpty && snapshot.unfinished == nil)
        #expect(fixture.summaries == ["“Reel.mov” is empty on this Mac, but not on the NAS."])
        #expect(fixture.drive.names == ["Reel.mov"])
    }

    /// Then there is nothing to stop anymore, only something to clean up.
    @Test func cancelingAfterTheSwapStillFinishesTheRestore() async throws {
        let fixture = try await Fixture(); defer { fixture.drive.remove() }
        let url = try fixture.drive.addEmptiedFile("Reel.mov", "footage")
        let id = try #require(await fixture.find().files.first?.id)
        fixture.drive.beforeCheck = { _, path in if path == url.path { withUnsafeCurrentTask { $0?.cancel() } } }
        await fixture.service.restore([id])
        let snapshot = try await fixture.settle()
        #expect(snapshot.files.isEmpty && snapshot.unfinished == nil && fixture.store.state.active == nil)
        #expect(fixture.summaries.dropFirst() == ["Restored “Reel.mov”."])
        #expect(try String(contentsOf: url, encoding: .utf8) == "footage")
    }

    /// A copy that stays is named in the history and, when the restore failed, in the list. Canceling isn't a failure.
    @Test(arguments: [false, true]) func saysWhichCopyItHadToLeave(isCanceled: Bool) async throws {
        let fixture = try await Fixture(); defer { fixture.drive.remove() }
        try fixture.drive.addEmptiedFile("Reel.mov", "footage")
        let id = try #require(await fixture.find().files.first?.id)
        fixture.drive.beforeCheck = { drive, path in if path.contains(".__requeued-") { drive.openInAnApp(URL(fileURLWithPath: path)) } }
        if isCanceled { fixture.drive.holdUploads() } else { fixture.drive.uploadFailures = 1 }
        let service = fixture.service, drive = fixture.drive
        await service.restore([id])
        if isCanceled {
            try await fixture.waitUntil { drive.names.contains { drive.isOpenInAnApp(drive.folder.appendingPathComponent($0)) } }
            await service.cancel()
        }
        let snapshot = try await fixture.settle()
        let copy = try #require(drive.names.first { $0.contains(".__requeued-") })
        let note = "The temporary copy “\(copy)” was changed or replaced, is in use, or couldn’t be removed. Check it before you delete it."
        let failure = "The new copy was changed, moved, or is open in an app, so the file wasn’t replaced."
        #expect(snapshot.failures == (isCanceled ? [:] : [id: "\(failure) \(note)"]))
        #expect(fixture.summaries.dropFirst() == (isCanceled ? [] : ["“Reel.mov” couldn’t be restored."]) + ["A temporary copy is still beside “Reel.mov”."])
        #expect(fixture.details.last?.hasSuffix(note) == true)
    }

    /// Otherwise the copy stays there unnoticed, and Synology Drive syncs it to every Mac.
    @Test(arguments: [false, true]) func saysWhereACopyWent(isClosedToThisApp: Bool) async throws {
        let fixture = try await Fixture(); defer { fixture.drive.remove() }
        let folder = try fixture.drive.addEmptiedFile("Client/Reel.mov", "footage").deletingLastPathComponent()
        let id = try #require(await fixture.find().files.first?.id), copy = Mutex(""), closed = fixture.drive.root.appendingPathComponent("Closed")
        defer { chmod(closed.path, 0o700) }
        fixture.drive.beforeCheck = { drive, path in
            drive.beforeCheck = nil
            let name = URL(fileURLWithPath: path).lastPathComponent
            copy.withLock { $0 = name }
            if isClosedToThisApp {
                try FileManager.default.createDirectory(at: closed, withIntermediateDirectories: true)
                try FileManager.default.moveItem(atPath: path, toPath: closed.appendingPathComponent(name).path)
                chmod(closed.path, 0)
            } else {
                try FileManager.default.moveItem(at: folder, to: drive.folder.appendingPathComponent("Renamed"))
            }
        }
        await fixture.service.restore([id])
        try await fixture.settle()
        #expect(fixture.summaries.dropFirst() == ["“Reel.mov” couldn’t be restored.", "A temporary copy of “Reel.mov” was moved during its restore."])
        let name = copy.withLock { $0 }
        let place = isClosedToThisApp ? "The temporary copy “\(name)” was moved to a folder this app can’t open." : "The temporary copy is now “\(name)” in the folder “Renamed”."
        #expect(fixture.details.last?.hasSuffix("\(place) Check it before you delete it.") == true)
        #expect(fixture.store.state.active == nil)
    }

    /// Two copies of this app can run at once. Neither may finish or undo a restore the other one is working on.
    @Test(arguments: [false, true]) func leavesTheRestoreOfAnotherCopyOfThisAppAlone(learnsOfTheEndEarly: Bool) async throws {
        let fixture = try await Fixture(); defer { fixture.drive.remove() }
        let first = try fixture.drive.addEmptiedFile("A.mov", "first"), second = try fixture.drive.addEmptiedFile("B.mov", "second")
        let other = try fixture.secondApp()
        await other.service.check()
        let ids = await fixture.find().files.map(\.id)
        await other.service.check()
        fixture.drive.holdUploads()
        await other.service.restore([ids[0]])
        try await fixture.waitForUpload(in: other.service)
        await fixture.service.restore([ids[1]])
        var snapshot = try await fixture.settle()
        #expect(snapshot.failures == [ids[1]: "Another restore hasn’t finished yet."])
        #expect(snapshot.unfinished == "The restore of “A.mov” will be finished when nothing else is working on that file.")
        #expect(fixture.drive.names.count == 3 && other.store.state.active != nil)
        fixture.drive.releaseUploads()
        await other.service.cancel()
        try await fixture.settle(other.service)
        if learnsOfTheEndEarly { try fixture.store.reload() }
        await fixture.service.check()
        #expect(await fixture.service.snapshot().unfinished == nil)
        #expect(fixture.summaries.dropFirst() == ["“B.mov” couldn’t be restored."])
        await fixture.service.restore(ids)
        snapshot = try await fixture.settle()
        #expect(snapshot.files.isEmpty && snapshot.failures.isEmpty)
        #expect(try String(contentsOf: first, encoding: .utf8) == "first")
        #expect(try String(contentsOf: second, encoding: .utf8) == "second")
    }
}
