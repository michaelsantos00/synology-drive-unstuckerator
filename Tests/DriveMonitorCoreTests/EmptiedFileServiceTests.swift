import Foundation
import Synchronization
import Testing
@testable import DriveMonitorCore

@Suite struct EmptiedFileServiceTests {
    private final class Fixture: Sendable {
        let drive: SynologyStandIn
        let store: EmptiedFileStore
        let service: EmptiedFileService
        let access = RepairAccess()
        private let events = Mutex<[ActivityEvent]>([])
        /// Nil while monitoring is paused.
        private let watched: Mutex<[String]?>
        private let duringCheck = Mutex<(@Sendable () async -> Void)?>(nil)

        init() async throws {
            let drive = try SynologyStandIn()
            self.drive = drive
            store = try EmptiedFileStore(root: drive.support.appendingPathComponent("EmptiedFiles"))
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

        /// Waits until nothing is being restored or queued.
        func settle() async throws -> EmptiedFilesSnapshot { try await waitUntil { $0.activeID == nil && $0.queued.isEmpty } }
        func waitForUpload() async throws { _ = try await waitUntil { $0.step == .uploading } }

        /// Fails instead of waiting forever for something that won't happen.
        private func waitUntil(_ isDone: (EmptiedFilesSnapshot) -> Bool) async throws -> EmptiedFilesSnapshot {
            let deadline = ContinuousClock.now + .seconds(30)
            while true {
                let snapshot = await service.snapshot()
                if isDone(snapshot) { return snapshot }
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
        let record = try fixture.store.begin(try #require(try fixture.drive.emptied("Reel.mov")), in: fixture.drive.folder.path)
        try Data("footage".utf8).write(to: record.stagedURL)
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
        var record = try fixture.store.begin(try #require(try fixture.drive.emptied("Client/Reel.mov")), in: fixture.drive.folder.path)
        try Data("footage".utf8).write(to: record.stagedURL)
        record.digest = try FileIntegrity.sha256(record.stagedURL)
        record.phase = .placing
        try fixture.store.save(record)
        try FileIntegrity.moveExclusively(url, record.setAsideURL)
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
        var record = try fixture.store.begin(try #require(try fixture.drive.emptied("Reel.mov")), in: fixture.drive.folder.path)
        try Data("footage".utf8).write(to: record.stagedURL)
        record.digest = try FileIntegrity.sha256(record.stagedURL)
        record.phase = .placing
        try fixture.store.save(record)
        try FileIntegrity.moveExclusively(url, record.setAsideURL)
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
}
