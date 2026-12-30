import Darwin
import Foundation
import Testing
@testable import DriveMonitorCore

@Suite struct RepairRecoveryTests {
    @Test func invalidRecoveryChoiceLeavesPublishedVerificationAvailable() async throws {
        let fixture = try RepairFixture(); defer { fixture.remove() }
        var record = try await fixture.publish()
        record.phase = .published; try fixture.store.save(record)
        let service = RepairRecovery(operations: fixture.store, access: RepairAccess(), undoRoot: fixture.undo)
        await #expect(throws: MonitoringError.self) {
            try await service.resolve(#require(record.finding), choice: .restoreArchivedOriginal)
        }
        #expect(try fixture.store.records().first?.phase == .published)
        #expect(FileManager.default.fileExists(atPath: try #require(record.publishedPath)))
    }

    @Test func expiryWriteFailureDoesNotUndoDurableCompletion() async throws {
        for writeLanded in [false, true] {
            let fixture = try RepairFixture(); defer { fixture.remove() }
            let record = try await fixture.publish()
            var finalizer = RetryFinalizer()
            finalizer.armExpiry = { id, root in
                if writeLanded { try UndoArchive.armExpiry(id: id, root: root) }
                throw CocoaError(.fileWriteUnknown)
            }
            let result = finalizer.finish(record: record, undoRoot: fixture.undo, persist: fixture.store.save)
            guard case .replacedWithWarning = result else { Issue.record("Completion must survive an expiry warning"); continue }
            #expect(try fixture.store.records().first?.phase == .succeeded)
            #expect(UndoArchive.records(in: fixture.undo).first?.purgeAllowed == writeLanded)
            #expect(try String(contentsOf: fixture.original, encoding: .utf8) == "original-bytes")
        }
    }

    @Test func readOnlyFilesCanPublishFinalizeUndoAndResolve() async throws {
        let fixture = try RepairFixture(); defer { fixture.remove() }
        #expect(chmod(fixture.original.path, 0o444) == 0)
        let record = try await fixture.publish()
        #expect(record.phase == .uploadAcknowledged)
        #expect(RetryFinalizer().finish(record: record, undoRoot: fixture.undo, persist: fixture.store.save) == .replaced(fixture.original))
        let service = RepairRecovery(operations: fixture.store, access: RepairAccess(), undoRoot: fixture.undo)
        let restored = try await service.undo(#require(record.finding))
        #expect(restored.disposition == .resolved)
        #expect(try String(contentsOf: fixture.original, encoding: .utf8) == "original-bytes")
        let pending = try RepairFixture(); defer { pending.remove() }
        #expect(chmod(pending.original.path, 0o444) == 0)
        let retry = try await pending.publish { _ in "fileproviderItems = ({ isUploaded = 0; isUploading = 1; });" }
        let resolver = RepairRecovery(operations: pending.store, access: RepairAccess(), undoRoot: pending.undo)
        let observing = try await resolver.resolve(#require(retry.finding), choice: .keepCurrentOriginal)
        #expect(observing.disposition == .observing)
        #expect(observing.retryPath == nil)
        #expect(try String(contentsOf: pending.original, encoding: .utf8) == "original-bytes")
    }

    @Test func undoStartsAFreshObservationOfTheRestoredOriginal() async throws {
        let fixture = try RepairFixture(); defer { fixture.remove() }
        let record = try await fixture.publish()
        #expect(RetryFinalizer().finish(record: record, undoRoot: fixture.undo, persist: fixture.store.save) == .replaced(fixture.original))
        let service = RepairRecovery(operations: fixture.store, access: RepairAccess(), undoRoot: fixture.undo)
        let closed = try await service.undo(#require(record.finding))
        let next = try #require(try fixture.store.records().first { $0.id == record.id }?.nextFinding)
        let restored = try FileIntegrity.sourceVersion(fixture.original)
        #expect(closed.disposition == .resolved && closed.hasRepairEvidence)
        #expect(next.id != closed.id && next.disposition == .observing && !next.hasRepairEvidence)
        #expect(next.inode == restored.inode && next.fileSize == restored.fileSize)
        // Monitoring checks it again and Fix stays available, but this version already used its automatic attempt.
        #expect(AutomaticRepairCoordinator.hasOperation(for: next, in: try fixture.store.records()))
    }

    @Test func refusedUndoKeepsCompletedOperationAndExpiry() async throws {
        let fixture = try RepairFixture(); defer { fixture.remove() }
        let record = try await fixture.publish()
        #expect(RetryFinalizer().finish(record: record, undoRoot: fixture.undo, persist: fixture.store.save) == .replaced(fixture.original))
        let finding = try #require(record.finding)
        let archive = try #require(UndoArchive.restorableRecord(findingID: finding.id, root: fixture.undo))
        try Data("newer-unique-edit".utf8).write(to: fixture.original)
        let service = RepairRecovery(operations: fixture.store, access: RepairAccess(), undoRoot: fixture.undo)
        await #expect(throws: UndoArchiveError.changedOccupant) { try await service.undo(finding) }
        #expect(try fixture.store.records().first?.phase == .succeeded)
        #expect(UndoArchive.records(in: fixture.undo).first?.expiresAt == archive.expiresAt)
        #expect(UndoArchive.records(in: fixture.undo).first?.purgeAllowed == true)
        #expect(try String(contentsOf: fixture.original, encoding: .utf8) == "newer-unique-edit")
    }

    @Test func explicitKeepCurrentArchivesRetryAndReleasesPath() async throws {
        let fixture = try RepairFixture(); defer { fixture.remove() }
        var record = try await fixture.publish()
        record.phase = .recoveryRequired; try fixture.store.save(record)
        try Data("version-B".utf8).write(to: fixture.original)
        let service = RepairRecovery(operations: fixture.store, access: RepairAccess(), undoRoot: fixture.undo)
        let result = try await service.resolve(#require(record.finding), choice: .keepCurrentOriginal)
        #expect(result.disposition == .observing)
        #expect(result.retryPath == nil)
        #expect(try fixture.store.pending(path: record.source.canonicalPath) == nil)
        #expect(try String(contentsOf: fixture.original, encoding: .utf8) == "version-B")
        #expect(!FileManager.default.fileExists(atPath: try #require(record.publishedPath)))
        #expect(try UndoArchive.purgeExpired(root: fixture.undo, now: .distantFuture) == 0)
        let retained = try #require(UndoArchive.records(in: fixture.undo).first)
        #expect(try String(contentsOf: UndoArchive.payloadURL(retained, root: fixture.undo), encoding: .utf8) == "original-bytes")
    }

    @Test func interruptedFinalizationHasAnExplicitRestorePath() async throws {
        let fixture = try RepairFixture(); defer { fixture.remove() }
        let record = try await fixture.publish()
        var finalizer = RetryFinalizer()
        finalizer.move = { _, _ in throw CocoaError(.fileWriteNoPermission) }
        _ = finalizer.finish(record: record, undoRoot: fixture.undo, persist: fixture.store.save)
        let service = RepairRecovery(operations: fixture.store, access: RepairAccess(), undoRoot: fixture.undo)
        let result = try await service.resolve(#require(record.finding), choice: .restoreArchivedOriginal)
        #expect(result.disposition == .observing)
        #expect(result.retryPath == nil)
        #expect(try String(contentsOf: fixture.original, encoding: .utf8) == "original-bytes")
        #expect(try fixture.store.pending(path: record.source.canonicalPath) == nil)
        #expect(try UndoArchive.purgeExpired(root: fixture.undo, now: .distantFuture) == 0)
    }

    /// A repair stopped in Recovery because its original was moved to another folder after the copy was published.
    private func movedAway(_ fixture: RepairFixture) async throws -> (record: RequeueJournal, moved: URL) {
        var record = try await fixture.publish()
        record.phase = .recoveryRequired; try fixture.store.save(record)
        let moved = fixture.root.appendingPathComponent("moved-by-user.mp4")
        try FileManager.default.moveItem(at: fixture.original, to: moved)
        return (record, moved)
    }

    @Test func aRepairCanCloseAfterItsWholeFolderMoved() async throws {
        let fixture = try RepairFixture(); defer { fixture.remove() }
        var record = try await fixture.publish()
        // The project folder is gone from the watched folder; only the private staged copy is left.
        let folder = fixture.root.appendingPathComponent("Moved Project"), staged = try #require(record.publishedPath)
        record.source.canonicalPath = folder.appendingPathComponent("original.mp4").path
        record.publishedPath = folder.appendingPathComponent("retry.mp4").path
        record.stagedPath = staged
        record.phase = .recoveryRequired
        record.finding?.canonicalPath = record.source.canonicalPath
        try fixture.store.save(record)
        let service = RepairRecovery(operations: fixture.store, access: RepairAccess(), undoRoot: fixture.undo)
        let closed = try await service.resolve(#require(record.finding), choice: .closeWithoutOriginal, watchedRoot: fixture.root.path)
        #expect(closed.disposition == .sourceChanged)
        #expect(try fixture.store.pending(path: record.source.canonicalPath) == nil)
        #expect(!FileManager.default.fileExists(atPath: staged) && UndoArchive.records(in: fixture.undo).count == 1)
    }

    @Test(arguments: [false, true]) func aRepairCopyCanTakeTheNameOfAMovedOriginal(dateChanged: Bool) async throws {
        let fixture = try RepairFixture(); defer { fixture.remove() }
        let (record, moved) = try await movedAway(fixture)
        if dateChanged {
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(120)], ofItemAtPath: try #require(record.publishedPath))
        }
        let service = RepairRecovery(operations: fixture.store, access: RepairAccess(), undoRoot: fixture.undo)
        let result = try await service.resolve(#require(record.finding), choice: .useRepairCopy)
        #expect(result.disposition == .observing && !result.hasRepairEvidence && result.id != record.finding?.id)
        #expect(result.inode == record.retryIdentity?.inode)
        #expect(try String(contentsOf: fixture.original, encoding: .utf8) == "original-bytes")
        #expect(!FileManager.default.fileExists(atPath: try #require(record.publishedPath)))
        #expect(try String(contentsOf: moved, encoding: .utf8) == "original-bytes")
        #expect(try fixture.store.pending(path: record.source.canonicalPath) == nil)
        #expect(try fixture.store.records().first?.finding?.disposition == .ignored)
        // The copy holds the version that was already repaired once, so auto-fix must not copy it again.
        #expect(AutomaticRepairCoordinator.hasOperation(for: result, in: try fixture.store.records()))
    }

    @Test func autoFixKnowsAUsedRepairCopyEvenAfterACrashRightBehindItsMove() async throws {
        let fixture = try RepairFixture(); defer { fixture.remove() }
        let (record, _) = try await movedAway(fixture)
        let copy = URL(fileURLWithPath: try #require(record.publishedPath)), finding = try #require(record.finding)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(120)], ofItemAtPath: copy.path)
        let service = RepairRecovery(operations: fixture.store, access: RepairAccess(), undoRoot: fixture.undo)
        // The move is refused, so the record is what a crash around it would leave.
        #expect(chmod(fixture.root.path, 0o500) == 0)
        await #expect(throws: (any Error).self) { try await service.resolve(finding, choice: .useRepairCopy) }
        #expect(chmod(fixture.root.path, 0o700) == 0)
        try FileIntegrity.moveExclusively(copy, fixture.original)
        let next = try await service.resolve(finding, choice: .keepCurrentOriginal)
        #expect(next.disposition == .observing)
        #expect(AutomaticRepairCoordinator.hasOperation(for: next, in: try fixture.store.records()))
        #expect(try String(contentsOf: fixture.original, encoding: .utf8) == "original-bytes")
    }

    /// The app makes the choice wait between its first check and the move. If the choice is late, that check sees the change.
    @Test func aRepairCopyThatAnAppIsSavingStaysWhereItIs() async throws {
        let fixture = try RepairFixture(); defer { fixture.remove() }
        let (record, _) = try await movedAway(fixture)
        let copy = URL(fileURLWithPath: try #require(record.publishedPath)), finding = try #require(record.finding)
        let service = RepairRecovery(operations: fixture.store, access: RepairAccess(), undoRoot: fixture.undo)
        var attempt: Task<FindingSnapshot, any Error>?
        var coordinationError: NSError?, saveError: (any Error)?
        NSFileCoordinator().coordinate(writingItemAt: copy, options: .forMerging, error: &coordinationError) { _ in
            attempt = Task.detached { try await service.resolve(finding, choice: .useRepairCopy) }
            Thread.sleep(forTimeInterval: 0.2)
            do { try Data("newer-contents".utf8).write(to: copy) } catch { saveError = error }
        }
        #expect(coordinationError == nil && saveError == nil)
        let choice = try #require(attempt)
        await #expect(throws: (any Error).self) { try await choice.value }
        #expect(try String(contentsOf: copy, encoding: .utf8) == "newer-contents")
        #expect(!FileManager.default.fileExists(atPath: fixture.original.path))
    }

    @Test(arguments: ["original present", "folder in the way", "copy changed", "copy missing", "no digest"])
    func aRepairCopyIsRefusedUnlessItIsVerifiedAndThePathIsEmpty(_ problem: String) async throws {
        let fixture = try RepairFixture(); defer { fixture.remove() }
        let (stopped, moved) = try await movedAway(fixture)
        var record = stopped
        let copy = URL(fileURLWithPath: try #require(record.publishedPath))
        switch problem {
        case "original present": try FileManager.default.moveItem(at: moved, to: fixture.original)
        case "folder in the way": try FileManager.default.createDirectory(at: fixture.original, withIntermediateDirectories: false)
        case "copy changed": try Data("edited-by-user".utf8).write(to: copy)
        case "copy missing": try FileManager.default.removeItem(at: copy)
        default: record.sourceSHA256 = nil; try fixture.store.save(record)
        }
        let before = try fixture.store.records()
        let service = RepairRecovery(operations: fixture.store, access: RepairAccess(), undoRoot: fixture.undo)
        await #expect(throws: (any Error).self) { try await service.resolve(#require(record.finding), choice: .useRepairCopy) }
        #expect(try fixture.store.records() == before)
        #expect(FileManager.default.fileExists(atPath: copy.path) == (problem != "copy missing"))
        #expect(UndoArchive.records(in: fixture.undo).isEmpty)
    }

    @Test(arguments: [true, false]) func aRepairCanCloseWithoutItsMovedOriginal(copyRemains: Bool) async throws {
        let fixture = try RepairFixture(); defer { fixture.remove() }
        let (record, moved) = try await movedAway(fixture)
        let copy = try #require(record.publishedPath), finding = try #require(record.finding)
        if !copyRemains { try FileManager.default.removeItem(atPath: copy) }
        let service = RepairRecovery(operations: fixture.store, access: RepairAccess(), undoRoot: fixture.undo)
        let closed = try await service.resolve(finding, choice: .closeWithoutOriginal, watchedRoot: fixture.root.path)
        // The row becomes history and no longer owns the path; a file moved back is checked like any other.
        #expect(closed.id == finding.id && closed.disposition == .sourceChanged)
        #expect(closed.providerState == MonitoringEngine.movedOrDeletedState && !closed.hasRepairEvidence)
        #expect(closed.attemptCount == 0 && closed.confirmationCount == 0)
        #expect(try fixture.store.pending(path: record.source.canonicalPath) == nil)
        // Detached, so relaunch does not put the repair's row back.
        let saved = try #require(try fixture.store.records().first)
        #expect(saved.phase == .ignored && saved.finding == nil && saved.nextFinding == nil)
        // Nothing is deleted or put at the original path: the copy waits in retained storage.
        #expect(!FileManager.default.fileExists(atPath: fixture.original.path) && !FileManager.default.fileExists(atPath: copy))
        #expect(try String(contentsOf: moved, encoding: .utf8) == "original-bytes")
        let retained = UndoArchive.records(in: fixture.undo)
        #expect(retained.count == (copyRemains ? 1 : 0))
        if let kept = retained.first {
            #expect(try String(contentsOf: UndoArchive.payloadURL(kept, root: fixture.undo), encoding: .utf8) == "original-bytes")
        }
        #expect(AutomaticRepairCoordinator.hasOperation(for: closed, in: try fixture.store.records()))
    }

    @Test(arguments: [true, false]) func aRepairStaysOpenWhileItsOriginalMayStillExist(folderIsOffline: Bool) async throws {
        let fixture = try RepairFixture(); defer { fixture.remove() }
        let (record, moved) = try await movedAway(fixture)
        if !folderIsOffline { try FileManager.default.moveItem(at: moved, to: fixture.original) }
        let watched = folderIsOffline ? fixture.root.appendingPathComponent("Unmounted").path : fixture.root.path
        let service = RepairRecovery(operations: fixture.store, access: RepairAccess(), undoRoot: fixture.undo)
        await #expect(throws: MonitoringError.self) {
            try await service.resolve(#require(record.finding), choice: .closeWithoutOriginal, watchedRoot: watched)
        }
        #expect(try fixture.store.records().first == record)
        #expect(FileManager.default.fileExists(atPath: try #require(record.publishedPath)))
    }

    @Test func metadataOnlyProviderChangeRetainsDigestProtection() async throws {
        let fixture = try RepairFixture(); defer { fixture.remove() }
        let record = try await fixture.publish { path in
            #expect(chmod(path, 0o600) == 0)
            return "fileproviderItems = ({ isUploaded = 1; documentSize = 14; });"
        }
        #expect(record.phase == .uploadAcknowledged)
        #expect(RetryFinalizer().finish(record: record, undoRoot: fixture.undo, persist: fixture.store.save) == .replaced(fixture.original))
    }

    @Test func unreadableJournalPreservesReadOnlyInventoryButBlocksRepair() async throws {
        let fixture = try RepairFixture(); defer { fixture.remove() }
        let record = try await fixture.publish()
        let bad = fixture.store.root.appendingPathComponent("broken.json")
        try Data("{ truncated".utf8).write(to: bad)
        #expect(try fixture.store.knownRecords().map(\.id) == [record.id])
        let unreadable = try fixture.store.inventory().unreadable.map { $0.standardizedFileURL.resolvingSymlinksInPath().path }
        #expect(unreadable == [bad.standardizedFileURL.resolvingSymlinksInPath().path])
        #expect(throws: MonitoringError.self) { try fixture.store.pending(path: "/unrelated/path") }
    }

    @Test func temporarilyMissingOriginalDoesNotPermanentlyDisableExpiry() throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("file.mp4")
        try Data("A".utf8).write(to: file)
        let hash = try FileIntegrity.sha256(file)
        let undo = root.appendingPathComponent("Undo")
        let record = try UndoArchive.store(file: file, findingID: UUID(), root: undo, operationID: UUID(), expectedReplacementSHA256: hash)
        try UndoArchive.armExpiry(id: record.id, root: undo)
        #expect(try UndoArchive.purgeExpired(root: undo, now: .distantFuture) == 0)
        #expect(UndoArchive.records(in: undo).first?.purgeAllowed == true)
        try Data("A".utf8).write(to: file)
        #expect(try UndoArchive.purgeExpired(root: undo, now: .distantFuture) == 1)
    }
}
