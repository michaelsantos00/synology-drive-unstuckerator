import Foundation
import Testing
import DriveMonitorCore
@testable import DriveMonitorUI

@Suite struct ManualRepairTests {
    @Test @MainActor func obsoleteExportSnapshotsStayInHistoryWithoutDuplicatingTheQueue() {
        let current = sample(path: "/fixture/episode.mp4", inode: 1, size: 2613281739, modified: Date())
        var old = current
        old.id = UUID(); old.fileSize = 193399887; old.disposition = .sourceChanged
        let model = AppModel(); model.desktopNotificationsEnabled = false
        model.findings = [old, current]
        #expect(model.discoveredFindings.map(\.id) == [current.id])
        #expect(model.badgeCount == 1)
        #expect(ActivityFilter.earlier.includes(old))
    }

    @Test @MainActor func automaticRepairDispatchesOnceAndCompletesThroughRealPipeline() async throws {
        let fixture = try await Fixture(); defer { fixture.remove() }
        let (finding, root) = try await fixture.prepareAutomatic()
        await fixture.runner.setMode(.uploaded)
        var calls = 0
        var callbacks = MonitorCallbacks()
        callbacks.loadRoots = { [root] }
        callbacks.loadFindings = { [finding] }
        callbacks.start = { _ in }
        callbacks.scan = { [finding] }
        callbacks.automaticRequeue = { id, allowed in
            calls += 1
            return try await ManualRequeueAction.perform(id: id, repository: fixture.repository,
                environment: fixture.environment, mode: .automatic, automaticAllowed: allowed)
        }
        let model = AppModel(callbacks: callbacks); model.desktopNotificationsEnabled = false
        await model.restoreSavedMonitoring()
        for _ in 0..<500 where !model.requeueInFlight.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(calls == 1)
        #expect(model.findings.first?.disposition == .requeueSucceeded)
        #expect(try fixture.environment.operations.records().count == 1)
        model.applyStoreUpdate(findings: [finding], events: []) // repeated stale delivery must not re-dispatch
        await Task.yield()
        #expect(calls == 1)
    }

    @Test func automaticRepairChecksOptInBaselineStabilityAndPauseBeforeCopying() async throws {
        for condition in ["disabled", "baseline", "existing", "young", "paused", "oneConfirmation", "attempted"] {
            let fixture = try await Fixture(); defer { fixture.remove() }
            var (finding, root) = try await fixture.prepareAutomatic()
            switch condition {
            case "disabled": root.automaticRequeueEnabled = false
            case "baseline": root.baselineCompletedAt = nil
            case "existing": finding.disposition = .existingNeedsReview
            case "young": root.minimumStableAge = 300
            case "oneConfirmation": finding.confirmationCount = 1
            case "attempted": finding.attemptCount = 1
            default: break
            }
            try await fixture.repository.save(root: root)
            try await fixture.repository.upsert(finding)
            do {
                _ = try await ManualRequeueAction.perform(id: finding.id, repository: fixture.repository,
                    environment: fixture.environment, mode: .automatic, automaticAllowed: { condition != "paused" })
                Issue.record("Auto-fix should block \(condition)")
            } catch { /* Expected: no operation or copy may exist. */ }
            #expect(try fixture.environment.operations.records().isEmpty)
            #expect(await fixture.runner.count == 0)
            #expect(try String(contentsOf: fixture.original, encoding: .utf8) == "original-A")
        }
    }

    @Test func automaticRepairRefusesVersionsWrittenBeforeReviewOrAlreadyAttempted() async throws {
        // A row recreated after the review (Clear History, rename) for a file written before it.
        do {
            let fixture = try await Fixture(); defer { fixture.remove() }
            var (finding, root) = try await fixture.prepareAutomatic()
            root.baselineCompletedAt = Date().addingTimeInterval(30)
            finding.firstDetectedAt = Date().addingTimeInterval(60)
            try await fixture.repository.save(root: root)
            try await fixture.repository.upsert(finding)
            do {
                _ = try await ManualRequeueAction.perform(id: finding.id, repository: fixture.repository,
                    environment: fixture.environment, mode: .automatic, automaticAllowed: { true })
                Issue.record("Auto-fix should refuse a version written before the setup review")
            } catch { /* Expected: nothing may be copied. */ }
            #expect(try fixture.environment.operations.records().isEmpty)
            #expect(await fixture.runner.count == 0)
        }
        // An earlier operation on the same content version, recorded under the file's old name.
        do {
            let fixture = try await Fixture(); defer { fixture.remove() }
            let (finding, _) = try await fixture.prepareAutomatic()
            let earlier = RequeueJournal(id: UUID(), phase: .ignored,
                source: SourceVersionKey(canonicalPath: fixture.root.appendingPathComponent("old name.mp4").path,
                    inode: try #require(finding.inode), fileSize: finding.fileSize, modificationTime: finding.modificationDate),
                updatedAt: Date())
            try fixture.environment.operations.save(earlier)
            do {
                _ = try await ManualRequeueAction.perform(id: finding.id, repository: fixture.repository,
                    environment: fixture.environment, mode: .automatic, automaticAllowed: { true })
                Issue.record("Auto-fix should refuse a version that already had an operation")
            } catch { /* Expected. */ }
            #expect(try fixture.environment.operations.records().map(\.id) == [earlier.id])
            #expect(await fixture.runner.count == 0)
            // The rule is automatic-only: a manual Fix of the same version still runs.
            let manual = try await ManualRequeueAction.perform(id: finding.id, repository: fixture.repository, environment: fixture.environment)
            #expect(manual.disposition == .requeueUploading)
        }
    }

    @Test func turningOffAutoFixDuringHashingPreventsPublication() async throws {
        let fixture = try await Fixture(); defer { fixture.remove() }
        let (finding, _) = try await fixture.prepareAutomatic()
        let permission = AutomaticPermission()
        var environment = fixture.environment
        environment.onProgress = { snapshot in
            if snapshot.sourceSHA256 != nil { await permission.disable() }
        }
        let result = try await ManualRequeueAction.perform(id: finding.id, repository: fixture.repository,
            environment: environment, mode: .automatic, automaticAllowed: { await permission.allowed })
        #expect(result.disposition != .requeueSucceeded)
        let record = try #require(try environment.operations.records().first)
        #expect(record.phase == .failed && record.publishedPath == nil)
        #expect(FileManager.default.fileExists(atPath: try #require(record.stagedPath)))
        #expect(try String(contentsOf: fixture.original, encoding: .utf8) == "original-A")
    }

    @Test @MainActor func automaticSettingPersistsAndPauseBlocksDispatch() async throws {
        let fixture = try await Fixture(); defer { fixture.remove() }
        var (finding, root) = try await fixture.prepareAutomatic()
        root.automaticRequeueEnabled = false
        try await fixture.repository.save(root: root)
        let originalRoot = root
        var callbacks = MonitorCallbacks()
        callbacks.loadRoots = { [originalRoot] }
        callbacks.loadFindings = { [finding] }
        callbacks.start = { _ in }
        callbacks.pause = { _ in }
        callbacks.saveRoot = { try await fixture.repository.save(root: $0) }
        var calls = 0
        callbacks.automaticRequeue = { _, _ in calls += 1; return nil }
        let model = AppModel(callbacks: callbacks); model.desktopNotificationsEnabled = false
        await model.restoreSavedMonitoring()
        #expect(!model.automaticRequeueEnabled && calls == 0)
        #expect(model.fileActionTitle(finding) == "Fix" && model.canRequeue(finding))
        model.setMonitoringEnabled(false)
        for _ in 0..<100 where model.changingMonitoring { try await Task.sleep(for: .milliseconds(5)) }
        model.setAutomaticRequeueEnabled(true)
        for _ in 0..<500 where model.savingAutomaticSetting { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.automaticRequeueEnabled && model.isPaused && calls == 0)
        #expect(try await fixture.repository.roots().first?.automaticRequeueEnabled == true)
        finding.disposition = .observing; finding.confirmationCount = 0; finding.errorCode = nil
        model.applyStoreUpdate(findings: [finding], events: [])
        #expect(model.fileActionTitle(finding) == "Fix" && !model.canRequeue(finding))
        model.setMonitoringEnabled(true)
        await Task.yield()
        #expect(calls == 0)
    }

    @Test func publishedRetrySurvivesTimeoutAndChangedSourceResume() async throws {
        let fixture = try await Fixture(); defer { fixture.remove() }
        let finding = try await ManualRequeueAction.perform(id: fixture.finding.id, repository: fixture.repository, environment: fixture.environment)
        #expect(finding.disposition == .requeueUploading)
        let retry = URL(fileURLWithPath: try #require(finding.retryPath))
        #expect(FileManager.default.fileExists(atPath: retry.path))
        try Data("newer-original-B".utf8).write(to: fixture.original)
        await fixture.runner.setMode(.uploaded)
        let resumed = try await ManualRequeueAction.perform(id: finding.id, repository: fixture.repository, environment: fixture.environment)
        #expect(resumed.disposition == .recoveryRequired)
        #expect(try String(contentsOf: fixture.original, encoding: .utf8) == "newer-original-B")
        #expect(try String(contentsOf: retry, encoding: .utf8) == "original-A")
        #expect(UndoArchive.records(in: fixture.environment.undoRoot).isEmpty)
        #expect(try fixture.environment.operations.records().count == 1)
    }

    @Test func uploadedRetryBecomesFixedOnlyAfterFinalPlacement() async throws {
        let fixture = try await Fixture(); defer { fixture.remove() }
        await fixture.runner.setMode(.uploaded)
        let finding = try await ManualRequeueAction.perform(id: fixture.finding.id, repository: fixture.repository, environment: fixture.environment)
        #expect(finding.disposition == .requeueSucceeded)
        #expect(finding.sourceSHA256 == finding.retrySHA256)
        #expect(finding.retryPath == finding.canonicalPath)
        let archive = try #require(UndoArchive.restorableRecord(findingID: finding.id, root: fixture.environment.undoRoot))
        #expect(archive.purgeAllowed == false)
        #expect(try fixture.environment.operations.records().first?.phase == .succeeded)
        #expect(try fixture.environment.operations.pending(path: fixture.original.path) != nil)
        // The fixture still reports -2005 for the final name: placed, but it needs a decision, not "fixed".
        #expect(finding.finalNameFailed && FindingQueue.attention.includes(finding) && !FindingQueue.recent.includes(finding))
        #expect(try fixture.environment.operations.records().first?.finalPathError != nil)
        await fixture.runner.acknowledgeFinalName()
        let checked = try await ManualRequeueAction.perform(id: finding.id, repository: fixture.repository, environment: fixture.environment)
        #expect(checked.disposition == .requeueSucceeded)
        #expect(!checked.finalNameFailed && FindingQueue.recent.includes(checked))
        #expect(try fixture.environment.operations.records().first?.finalPathError == nil)
        #expect(try fixture.environment.operations.records().first?.finalPathVerifiedAt != nil)
        #expect(try fixture.environment.operations.pending(path: fixture.original.path) == nil)
        #expect(UndoArchive.restorableRecord(findingID: finding.id, root: fixture.environment.undoRoot)?.purgeAllowed == true)
        #expect(try fixture.environment.operations.records().count == 1)
    }

    @Test func finalNameFailureSurvivesTransientAndAmbiguousChecks() async throws {
        let fixture = try await Fixture(); defer { fixture.remove() }
        await fixture.runner.setMode(.uploaded)
        let failed = try await ManualRequeueAction.perform(id: fixture.finding.id, repository: fixture.repository, environment: fixture.environment)
        #expect(failed.finalNameFailed)
        // A check that cannot finish keeps the failure and its explanation.
        await fixture.runner.setFinalName(output: nil, throwing: true)
        let transient = try await ManualRequeueAction.perform(id: failed.id, repository: fixture.repository, environment: fixture.environment)
        #expect(transient.finalNameFailed && transient.eligibilityBlockReason?.contains("failed to upload") == true)
        // A momentarily missing provider item says nothing new about the upload.
        await fixture.runner.setFinalName(output: "fileproviderctl: couldn't find a file")
        let missing = try await ManualRequeueAction.perform(id: failed.id, repository: fixture.repository, environment: fixture.environment)
        #expect(missing.finalNameFailed)
        // Uploading again clears it.
        await fixture.runner.setFinalName(output: "fileproviderItems = ({ isUploaded = 0; isUploading = 1; });")
        let moving = try await ManualRequeueAction.perform(id: failed.id, repository: fixture.repository, environment: fixture.environment)
        #expect(!moving.finalNameFailed && moving.disposition == .requeueSucceeded)
    }

    @Test func editingThePlacedReplacementHandsTheFileToRecovery() async throws {
        let fixture = try await Fixture(); defer { fixture.remove() }
        await fixture.runner.setMode(.uploaded)
        _ = try await ManualRequeueAction.perform(id: fixture.finding.id, repository: fixture.repository, environment: fixture.environment)
        // Placed; the final name is still uploading.
        await fixture.runner.setFinalName(output: "fileproviderItems = ({ isUploaded = 0; isUploading = 1; });")
        let placed = try await ManualRequeueAction.perform(id: fixture.finding.id, repository: fixture.repository, environment: fixture.environment)
        #expect(placed.disposition == .requeueSucceeded && !placed.finalNameFailed)
        // The user saves over the replacement before Synology acknowledges the final name.
        try Data("edited-after-placement".utf8).write(to: fixture.original)
        let changed = try await ManualRequeueAction.perform(id: placed.id, repository: fixture.repository, environment: fixture.environment)
        #expect(changed.disposition == .recoveryRequired)
        #expect(changed.eligibilityBlockReason?.contains("Keep Current Original") == true)
        // The original stays retained without expiry, and keeping the edit releases the path for monitoring.
        let archive = try #require(UndoArchive.records(in: fixture.environment.undoRoot).first)
        #expect(archive.purgeAllowed == false)
        let recovery = RepairRecovery(operations: fixture.environment.operations, access: fixture.environment.access, undoRoot: fixture.environment.undoRoot)
        let fresh = try await recovery.resolve(changed, choice: .keepCurrentOriginal)
        #expect(fresh.disposition == .observing)
        #expect(try fixture.environment.operations.pending(path: fixture.original.path) == nil)
        #expect(try String(contentsOf: fixture.original, encoding: .utf8) == "edited-after-placement")
        #expect(FileManager.default.fileExists(atPath: UndoArchive.payloadURL(archive, root: fixture.environment.undoRoot).path))
    }

    @Test func anEditThatKeepsSizeAndModificationTimeStillGoesToRecovery() async throws {
        let fixture = try await Fixture(); defer { fixture.remove() }
        await fixture.runner.setMode(.uploaded)
        _ = try await ManualRequeueAction.perform(id: fixture.finding.id, repository: fixture.repository, environment: fixture.environment)
        await fixture.runner.setFinalName(output: "fileproviderItems = ({ isUploaded = 0; isUploading = 1; });")
        let placed = try await ManualRequeueAction.perform(id: fixture.finding.id, repository: fixture.repository, environment: fixture.environment)
        #expect(placed.disposition == .requeueSucceeded)
        // Same length, then the modification time is put back: only the change time and the bytes differ.
        var before = stat()
        #expect(lstat(fixture.original.path, &before) == 0)
        try Data("original-B".utf8).write(to: fixture.original)
        var times = [before.st_atimespec, before.st_mtimespec]
        #expect(utimensat(AT_FDCWD, fixture.original.path, &times, 0) == 0)
        let changed = try await ManualRequeueAction.perform(id: placed.id, repository: fixture.repository, environment: fixture.environment)
        #expect(changed.disposition == .recoveryRequired)
    }

    @Test func closingAStoppedRepairAfterItsRowMovedOnKeepsTheRow() async throws {
        let fixture = try await Fixture(); defer { fixture.remove() }
        let probe = WriterOpensDuringPublication()
        var environment = fixture.environment
        environment.writeProbe = { _ in await probe.open() }
        let stopped = try await ManualRequeueAction.perform(id: fixture.finding.id, repository: fixture.repository, environment: environment)
        #expect(stopped.disposition == .requeueFailed)
        let operation = try #require(try environment.operations.records().first)
        let staged = try #require(operation.stagedPath)
        #expect(operation.phase == .failed && FileManager.default.fileExists(atPath: staged))
        // Check Again confirmed the failure again, so the row moved on.
        var current = stopped; current.disposition = .actionable
        try await fixture.repository.upsert(current)
        let recovery = RepairRecovery(operations: environment.operations, access: environment.access, undoRoot: environment.undoRoot)
        let result = try await recovery.resolve(current, choice: .keepCurrentOriginal)
        #expect(result == current)
        let closed = try #require(try environment.operations.records().first { $0.id == operation.id })
        #expect(closed.phase == .ignored && closed.finding == nil)
        #expect(!FileManager.default.fileExists(atPath: staged))
        #expect(UndoArchive.records(in: environment.undoRoot).contains { $0.operationID == operation.id })
        #expect(try await fixture.repository.finding(id: current.id)?.disposition == .actionable)
    }

    @Test func relaunchDoesNotPutAStoppedRepairBackOverARowThatMovedOn() async throws {
        let fixture = try await Fixture(); defer { fixture.remove() }
        let probe = WriterOpensDuringPublication()
        var environment = fixture.environment
        environment.writeProbe = { _ in await probe.open() }
        let stopped = try await ManualRequeueAction.perform(id: fixture.finding.id, repository: fixture.repository, environment: environment)
        #expect(stopped.disposition == .requeueFailed)
        // Check Again found the file uploaded.
        var resolved = stopped; resolved.disposition = .resolved; resolved.providerState = "Synology reports uploaded"
        try await fixture.repository.upsert(resolved)
        try await restoreRepairOperations(environment, fixture.repository)
        #expect(try await fixture.repository.finding(id: stopped.id)?.disposition == .resolved)
        // If the row itself is gone while the staged copy waits for review, the stop is listed again.
        try await fixture.repository.remove(id: stopped.id)
        try await restoreRepairOperations(environment, fixture.repository)
        #expect(try await fixture.repository.finding(id: stopped.id)?.disposition == .requeueFailed)
        // Without a staged copy there is nothing to review, so nothing comes back.
        try await fixture.repository.remove(id: stopped.id)
        try FileManager.default.removeItem(atPath: try #require(try environment.operations.records().first?.stagedPath))
        try await restoreRepairOperations(environment, fixture.repository)
        #expect(try await fixture.repository.finding(id: stopped.id) == nil)
    }

    @Test(arguments: [true, false]) func relaunchRepairsARowLeftInProgressWhenTheAppStoppedMidStop(keepsCopy: Bool) async throws {
        let fixture = try await Fixture(); defer { fixture.remove() }
        let probe = WriterOpensDuringPublication()
        var environment = fixture.environment
        environment.writeProbe = { _ in await probe.open() }
        let stopped = try await ManualRequeueAction.perform(id: fixture.finding.id, repository: fixture.repository, environment: environment)
        if !keepsCopy { try FileManager.default.removeItem(atPath: try #require(try environment.operations.records().first?.stagedPath)) }
        // The app stopped after saving the stop but before updating the row.
        var inProgress = stopped; inProgress.disposition = .requeuePreparing; inProgress.providerState = "Copy verified"
        try await fixture.repository.upsert(inProgress)
        try await restoreRepairOperations(environment, fixture.repository)
        #expect(try await fixture.repository.finding(id: stopped.id)?.disposition == .requeueFailed)
    }

    @Test func anOlderStoppedRepairClosesWithoutTouchingANewerRepair() async throws {
        let fixture = try await Fixture(); defer { fixture.remove() }
        let probe = WriterOpensDuringPublication()
        var stopping = fixture.environment
        stopping.writeProbe = { _ in await probe.open() }
        let stopped = try await ManualRequeueAction.perform(id: fixture.finding.id, repository: fixture.repository, environment: stopping)
        let first = try #require(try fixture.environment.operations.records().first)
        let staged = try #require(first.stagedPath)
        // Check Again confirmed it again, and a second Fix placed a replacement.
        var again = stopped; again.disposition = .actionable
        try await fixture.repository.upsert(again)
        await fixture.runner.setMode(.uploaded)
        let placed = try await ManualRequeueAction.perform(id: again.id, repository: fixture.repository, environment: fixture.environment)
        #expect(placed.disposition == .requeueSucceeded)
        await fixture.runner.acknowledgeFinalName()
        let verified = try await ManualRequeueAction.perform(id: again.id, repository: fixture.repository, environment: fixture.environment)
        #expect(verified.disposition == .requeueSucceeded)
        let second = try #require(try fixture.environment.operations.records().first { $0.id != first.id })
        let recovery = RepairRecovery(operations: fixture.environment.operations, access: fixture.environment.access, undoRoot: fixture.environment.undoRoot)
        // A completed repair is not a recovery decision: resolving it would discard its Undo.
        await #expect(throws: MonitoringError.self) { try await recovery.resolve(verified, choice: .keepCurrentOriginal) }
        #expect(try fixture.environment.operations.records().first { $0.id == second.id } == second)
        try await recovery.closeStopped(operationID: first.id)
        let records = try fixture.environment.operations.records()
        #expect(records.first { $0.id == first.id }?.phase == .ignored)
        #expect(records.first { $0.id == second.id } == second)
        #expect(!FileManager.default.fileExists(atPath: staged))
        #expect(try await fixture.repository.finding(id: placed.id)?.disposition == .requeueSucceeded)
        // Undo still restores the original afterwards.
        let undone = try await recovery.undo(verified)
        #expect(undone.disposition == .resolved)
        #expect(try String(contentsOf: fixture.original, encoding: .utf8) == "original-A")
    }

    @Test func aStoppedRepairWhoseOriginalIsGoneCanStillBeClosed() async throws {
        let fixture = try await Fixture(); defer { fixture.remove() }
        let probe = WriterOpensDuringPublication()
        var environment = fixture.environment
        environment.writeProbe = { _ in await probe.open() }
        let stopped = try await ManualRequeueAction.perform(id: fixture.finding.id, repository: fixture.repository, environment: environment)
        #expect(stopped.disposition == .requeueFailed)
        try FileManager.default.removeItem(at: fixture.original)
        let recovery = RepairRecovery(operations: environment.operations, access: environment.access, undoRoot: environment.undoRoot)
        let result = try await recovery.resolve(stopped, choice: .keepCurrentOriginal)
        #expect(result == stopped)
        #expect(try environment.operations.records().first?.phase == .ignored)
    }

    @Test func recoveryAlwaysOffersAChoiceThatCanBeUsed() {
        for bits in 0..<32 {
            let exists = bits & 1 != 0, occupied = exists || bits & 2 != 0, archive = bits & 4 != 0
            let restore = archive && !occupied && bits & 8 != 0, copy = bits & 16 != 0
            let options = RecoveryOptions(originalExists: exists, originalOccupied: occupied, hasArchive: archive,
                                          canRestore: restore, hasUsableCopy: copy)
            let usable = options.choices.filter(options.isAvailable)
            #expect(options.isAvailable(.keepCurrentOriginal) == exists)
            #expect(options.isAvailable(.restoreArchivedOriginal) == restore)
            #expect(options.isAvailable(.useRepairCopy) == (copy && !occupied))
            #expect(options.isAvailable(.closeWithoutOriginal) == !occupied)
            // Only a folder or link in the way leaves nothing to choose; the note says to move it.
            #expect(!usable.isEmpty || (occupied && !exists && options.note.contains("Move it away")))
        }
    }

    @Test func aFileMovedBackAfterItsRepairClosedIsCheckedAgain() async throws {
        let fixture = try await Fixture(); defer { fixture.remove() }
        try FileManager.default.createDirectory(at: fixture.environment.undoRoot, withIntermediateDirectories: true)
        let pending = try await ManualRequeueAction.perform(id: fixture.finding.id, repository: fixture.repository, environment: fixture.environment)
        let elsewhere = fixture.root.deletingLastPathComponent().appendingPathComponent("moved-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: elsewhere) }
        try FileManager.default.moveItem(at: fixture.original, to: elsewhere)
        let recovery = RepairRecovery(operations: fixture.environment.operations, access: fixture.environment.access, undoRoot: fixture.environment.undoRoot)
        let closed = try await recovery.resolve(pending, choice: .closeWithoutOriginal, watchedRoot: fixture.root.path)
        try await fixture.repository.upsert(closed)
        // Relaunch leaves the closed row alone.
        try await restoreRepairOperations(fixture.environment, fixture.repository)
        #expect(try await fixture.repository.findings(matching: nil).map(\.disposition) == [.sourceChanged])
        try FileManager.default.moveItem(at: elsewhere, to: fixture.original)
        let root = WatchedRootSnapshot(id: closed.rootIdentifier, path: fixture.root.path, displayName: "Fixture",
            enabled: true, extensions: ["mp4"], ignorePatterns: ["*/Undo/*", "*/Staging/*"], minimumStableAge: 0, automaticRequeueEnabled: false)
        let engine = MonitoringEngine(store: fixture.repository, repairAccess: fixture.environment.access,
            pendingRepair: { try fixture.environment.operations.knownPending(path: $0) != nil },
            saveRoot: { try await fixture.repository.save(root: $0) }, runner: fixture.runner,
            interpreting: ProductionInterpretation.standard, watcherFactory: { RecoveryScanWatcher() }, schedulesReconciliation: false)
        try await engine.start(roots: [root])
        #expect(try await engine.evaluateFile(fixture.original.path) == .evaluated)
        await engine.stop()
        let again = try #require(try await fixture.repository.findings(matching: nil).first)
        #expect(again.disposition == .observing && again.errorCode == -2005 && again.confirmationCount == 1)
    }

    @Test func aFolderAtTheOriginalPathAfterPlacementGoesToRecovery() async throws {
        let fixture = try await Fixture(); defer { fixture.remove() }
        await fixture.runner.setMode(.uploaded)
        _ = try await ManualRequeueAction.perform(id: fixture.finding.id, repository: fixture.repository, environment: fixture.environment)
        await fixture.runner.setFinalName(output: "fileproviderItems = ({ isUploaded = 0; isUploading = 1; });")
        let placed = try await ManualRequeueAction.perform(id: fixture.finding.id, repository: fixture.repository, environment: fixture.environment)
        #expect(placed.disposition == .requeueSucceeded)
        let moved = fixture.root.appendingPathComponent("moved-away.mp4")
        try FileManager.default.moveItem(at: fixture.original, to: moved)
        try FileManager.default.createDirectory(at: fixture.original, withIntermediateDirectories: false)
        let changed = try await ManualRequeueAction.perform(id: placed.id, repository: fixture.repository, environment: fixture.environment)
        #expect(changed.disposition == .recoveryRequired)
        #expect(changed.eligibilityBlockReason?.contains("folder or link") == true)
    }

    @Test func completedReplacementIsNotRediscoveredAsANewAutomaticSource() async throws {
        let fixture = try await Fixture(); defer { fixture.remove() }
        let (finding, savedRoot) = try await fixture.prepareAutomatic()
        var root = savedRoot
        root.ignorePatterns = ["*/Undo/*", "*/Staging/*", "*/Journals/*"]
        await fixture.runner.setMode(.uploaded)
        _ = try await ManualRequeueAction.perform(id: finding.id, repository: fixture.repository, environment: fixture.environment)
        await fixture.runner.acknowledgeFinalName()
        let completed = try await ManualRequeueAction.perform(id: finding.id, repository: fixture.repository, environment: fixture.environment)
        #expect(completed.inode == (try FileIntegrity.identity(fixture.original)).inode)
        let engine = MonitoringEngine(store: fixture.repository, repairAccess: fixture.environment.access,
            pendingRepair: { try fixture.environment.operations.knownPending(path: $0) != nil },
            saveRoot: { try await fixture.repository.save(root: $0) }, runner: fixture.runner,
            interpreting: ProductionInterpretation.standard, watcherFactory: { RecoveryScanWatcher() }, schedulesReconciliation: false)
        try await engine.start(roots: [root])
        let before = await fixture.runner.count
        try await engine.reconcile()
        #expect(await fixture.runner.count == before)
        #expect(try await fixture.repository.findings(matching: nil).count == 1)
        await engine.stop()
    }

    @Test func writerReopenedBeforeFinalizationDefersArchive() async throws {
        let fixture = try await Fixture(); defer { fixture.remove() }
        await fixture.runner.setMode(.uploaded)
        let probe = ReopenedWriter()
        var environment = fixture.environment
        environment.writeProbe = { _ in await probe.open() }
        let finding = try await ManualRequeueAction.perform(id: fixture.finding.id, repository: fixture.repository, environment: environment)
        #expect(finding.disposition == .requeueUploading)
        #expect(try environment.operations.records().first?.phase == .uploadAcknowledged)
        #expect(UndoArchive.records(in: environment.undoRoot).isEmpty)
        #expect(try String(contentsOf: fixture.original, encoding: .utf8) == "original-A")
        #expect(FileManager.default.fileExists(atPath: try #require(finding.retryPath)))
    }

    @Test func aNewVersionCanBeRepairedAfterUndo() async throws {
        let fixture = try await Fixture(); defer { fixture.remove() }
        await fixture.runner.setMode(.uploaded)
        let fixed = try await ManualRequeueAction.perform(id: fixture.finding.id, repository: fixture.repository, environment: fixture.environment)
        let recovery = RepairRecovery(operations: fixture.environment.operations, access: fixture.environment.access, undoRoot: fixture.environment.undoRoot)
        let restored = try await recovery.undo(fixed)
        try await fixture.repository.upsert(restored)
        try Data("new-version-B".utf8).write(to: fixture.original)
        let identity = try FileIntegrity.sourceVersion(fixture.original)
        let next = sample(path: identity.canonicalPath, inode: identity.inode, size: identity.fileSize, modified: identity.modificationTime)
        try await fixture.repository.upsert(next)
        let repaired = try await ManualRequeueAction.perform(id: next.id, repository: fixture.repository, environment: fixture.environment)
        #expect(repaired.disposition == .requeueSucceeded)
        #expect(try String(contentsOf: fixture.original, encoding: .utf8) == "new-version-B")
    }

    @Test func resolvedRecoveryCreatesAFreshRepairableObservation() async throws {
        let fixture = try await Fixture(); defer { fixture.remove() }
        let pending = try await ManualRequeueAction.perform(id: fixture.finding.id, repository: fixture.repository, environment: fixture.environment)
        let recovery = RepairRecovery(operations: fixture.environment.operations, access: fixture.environment.access, undoRoot: fixture.environment.undoRoot)
        var observing = try await recovery.resolve(pending, choice: .keepCurrentOriginal)
        let old = try #require(try fixture.environment.operations.records().first?.finding)
        #expect(old.disposition == .ignored)
        #expect(observing.id != old.id)
        #expect(observing.retryPath == nil && observing.confirmationCount == 0)
        try await fixture.repository.upsert(old)
        try await fixture.repository.upsert(observing)
        let clock = RecoveryScanClock()
        let root = WatchedRootSnapshot(id: observing.rootIdentifier, path: fixture.root.path, displayName: "Fixture",
            enabled: true, extensions: ["mp4"], ignorePatterns: ["*/Undo/*", "*/Staging/*"], minimumStableAge: 0, automaticRequeueEnabled: false)
        let repository = fixture.repository
        let engine = MonitoringEngine(store: repository, repairAccess: fixture.environment.access,
            saveRoot: { try await repository.save(root: $0) }, runner: fixture.runner,
            interpreting: ProductionInterpretation.standard, watcherFactory: { RecoveryScanWatcher() },
            schedulesReconciliation: false, now: { clock.now })
        try await engine.start(roots: [root])
        try await engine.scanNow()
        clock.advance()
        try await engine.scanNow()
        await engine.stop()
        observing = try #require(try await repository.findings(matching: nil).first(where: { $0.id == observing.id }))
        #expect(observing.disposition == .existingNeedsReview && observing.confirmationCount == 2)
        await fixture.runner.setMode(.uploaded)
        let repaired = try await ManualRequeueAction.perform(id: observing.id, repository: fixture.repository, environment: fixture.environment)
        #expect(repaired.disposition == .requeueSucceeded)
        #expect(try String(contentsOf: fixture.original, encoding: .utf8) == "original-A")
    }

    /// A repair stopped in Recovery because the original was replaced after its copy was published.
    private func replacedDuringRepair(_ fixture: Fixture, removesCopy: Bool = true, age: TimeInterval = 60) async throws -> (FindingSnapshot, UUID) {
        try FileManager.default.createDirectory(at: fixture.environment.undoRoot, withIntermediateDirectories: true)
        let published = try await ManualRequeueAction.perform(id: fixture.finding.id, repository: fixture.repository, environment: fixture.environment)
        #expect(published.disposition == .requeueUploading)
        if removesCopy { try FileManager.default.removeItem(atPath: try #require(published.retryPath)) }
        try FileManager.default.removeItem(at: fixture.original)
        try Data("newer-export-B".utf8).write(to: fixture.original)
        try FileManager.default.setAttributes([.modificationDate: fixture.finding.modificationDate.addingTimeInterval(age)],
                                              ofItemAtPath: fixture.original.path)
        let stopped = try await ManualRequeueAction.perform(id: published.id, repository: fixture.repository, environment: fixture.environment)
        #expect(stopped.disposition == .recoveryRequired)
        return (stopped, try #require(try fixture.environment.operations.records().first?.id))
    }

    @Test func aRepairReplacedByANewerUploadedVersionClosesItself() async throws {
        let fixture = try await Fixture(); defer { fixture.remove() }
        let (stopped, operationID) = try await replacedDuringRepair(fixture)
        #expect(stopped.eligibilityBlockReason?.contains("the repair copy is not") == true)
        await fixture.runner.setFinalName(output: "fileproviderItems = ({ isUploaded = 1; isUploading = 0; documentSize = 14; });")
        #expect(try await ManualRequeueAction.closeSuperseded(operationID: operationID, repository: fixture.repository, environment: fixture.environment))
        let closed = try #require(try await fixture.repository.finding(id: stopped.id))
        #expect(closed.disposition == .resolved && closed.providerState == FindingRequeue.supersededState)
        #expect(!FindingQueue.attention.includes(closed))
        // The path is released for monitoring, the file is untouched, and a relaunch does not reopen the repair.
        #expect(try fixture.environment.operations.pending(path: fixture.original.path) == nil)
        #expect(try String(contentsOf: fixture.original, encoding: .utf8) == "newer-export-B")
        try await restoreRepairOperations(fixture.environment, fixture.repository)
        #expect(try await fixture.repository.finding(id: stopped.id)?.disposition == .resolved)
        #expect(try await fixture.repository.findings(matching: nil).count == 1)
        #expect(try await !ManualRequeueAction.closeSuperseded(operationID: operationID, repository: fixture.repository, environment: fixture.environment))
    }

    @Test(arguments: ["copy", "older", "missing", "archived", "uploading", "failed", "otherSize", "unavailable"])
    func aStoppedRepairStaysOpenWhileADecisionRemains(_ condition: String) async throws {
        let fixture = try await Fixture(); defer { fixture.remove() }
        let (stopped, operationID) = try await replacedDuringRepair(fixture, removesCopy: condition != "copy", age: condition == "older" ? -60 : 60)
        var output = "fileproviderItems = ({ isUploaded = 1; isUploading = 0; });"
        switch condition {
        case "missing": try FileManager.default.removeItem(at: fixture.original)
        case "archived":
            var record = try #require(try fixture.environment.operations.records().first)
            record.archiveID = UUID()
            try fixture.environment.operations.save(record)
        case "uploading": output = "fileproviderItems = ({ isUploaded = 0; isUploading = 1; });"
        case "failed": output = "fileproviderItems = ({ isUploaded = 0; uploadingError = \"Error Domain=NSFileProviderErrorDomain Code=-2005\"; });"
        case "otherSize": output = "fileproviderItems = ({ isUploaded = 1; isUploading = 0; documentSize = 10; });"
        default: break
        }
        await fixture.runner.setFinalName(output: output, throwing: condition == "unavailable")
        let closed = (try? await ManualRequeueAction.closeSuperseded(operationID: operationID, repository: fixture.repository, environment: fixture.environment)) ?? false
        #expect(!closed)
        #expect(try await fixture.repository.finding(id: stopped.id)?.disposition == .recoveryRequired)
        #expect(try fixture.environment.operations.records().first?.phase == .recoveryRequired)
    }

    @Test func aFileReplacedWhileSynologyAnswersKeepsTheRepairOpen() async throws {
        let fixture = try await Fixture(); defer { fixture.remove() }
        let (_, operationID) = try await replacedDuringRepair(fixture)
        var environment = fixture.environment
        environment.runner = ReplacingRunner(file: fixture.original)
        #expect(try await !ManualRequeueAction.closeSuperseded(operationID: operationID, repository: fixture.repository, environment: environment))
        #expect(try environment.operations.records().first?.phase == .recoveryRequired)
    }

    @Test(arguments: [true, false], [true, false])
    func aStoppedRepairNamesOnlyTheCopiesThatExist(original: Bool, copy: Bool) async throws {
        let fixture = try await Fixture(); defer { fixture.remove() }
        let published = try await ManualRequeueAction.perform(id: fixture.finding.id, repository: fixture.repository, environment: fixture.environment)
        if original { try Data("newer-export-B".utf8).write(to: fixture.original) }
        else { try FileManager.default.removeItem(at: fixture.original) }
        if !copy { try FileManager.default.removeItem(atPath: try #require(published.retryPath)) }
        let stopped = try await ManualRequeueAction.perform(id: published.id, repository: fixture.repository, environment: fixture.environment)
        let expected = switch (original, copy) {
        case (true, true): "both still in the folder"
        case (true, false): "the repair copy is not"
        case (false, true): "the original is not"
        case (false, false): "Neither the original nor the repair copy"
        }
        #expect(stopped.eligibilityBlockReason?.contains(expected) == true)
    }

    @Test func legacyRetryIsNeverRepublished() async throws {
        let fixture = try await Fixture(); defer { fixture.remove() }
        var legacy = fixture.finding
        legacy.disposition = .requeueUploading; legacy.retryPath = fixture.original.path + ".retry"
        try Data("old retry".utf8).write(to: URL(fileURLWithPath: legacy.retryPath!))
        try await fixture.repository.upsert(legacy)
        let result = try await ManualRequeueAction.perform(id: legacy.id, repository: fixture.repository, environment: fixture.environment)
        #expect(result.disposition == .recoveryRequired)
        #expect(try fixture.environment.operations.records().isEmpty)
        #expect(await fixture.runner.count == 0)
    }

    @Test @MainActor func resetKeepsInFlightGuardAndFailedFixIsDisabled() async throws {
        let barrier = WaitingAction()
        var callbacks = MonitorCallbacks()
        callbacks.requeue = { _ in await barrier.wait(); return nil }
        callbacks.resetQueueStore = { [] }
        let model = AppModel(callbacks: callbacks)
        model.desktopNotificationsEnabled = false
        let finding = sample(path: "/fixture/a.mp4", inode: 1, size: 1, modified: Date())
        model.findings = [finding]
        model.requeue(id: finding.id)
        while !(await barrier.waiting) { await Task.yield() }
        model.resetQueue()
        #expect(model.requeueInFlight.contains(finding.id))
        model.requeue(id: finding.id)
        #expect(await barrier.count == 1)
        await barrier.release()
        while model.requeueInFlight.contains(finding.id) { await Task.yield() }
        var failed = finding; failed.disposition = .requeueFailed
        #expect(!model.canRequeue(failed))
    }

    @Test @MainActor func unavailableRootStillLoadsRecoveryHistory() async throws {
        var callbacks = MonitorCallbacks()
        let finding = sample(path: "/missing/root/a.mp4", inode: 1, size: 1, modified: Date())
        callbacks.loadFindings = { [finding] }
        callbacks.loadRoots = { [WatchedRootSnapshot(id: UUID(), path: "/missing/root", displayName: "Offline", enabled: true,
            extensions: ["mp4"], ignorePatterns: [], minimumStableAge: 300, automaticRequeueEnabled: false)] }
        callbacks.start = { _ in throw CocoaError(.fileReadNoSuchFile) }
        let model = AppModel(callbacks: callbacks); model.desktopNotificationsEnabled = false
        await model.restoreSavedMonitoring()
        #expect(model.findings.map(\.id) == [finding.id])
        #expect(model.lastErrorText?.contains("saved folders") == false) // They did load, so the error isn't about them.
    }
}

private struct Fixture: Sendable {
    let root: URL
    let original: URL
    let finding: FindingSnapshot
    let repository: FindingRepository
    let runner: FixtureRunner
    let environment: ManualRequeueAction.Environment
    init() async throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("ui-repair-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        original = root.appendingPathComponent("episode.mp4")
        try Data("original-A".utf8).write(to: original)
        let identity = try FileIntegrity.sourceVersion(original)
        finding = sample(path: identity.canonicalPath, inode: identity.inode, size: identity.fileSize, modified: identity.modificationTime)
        repository = try FindingRepository(inMemory: true)
        try await repository.upsert(finding)
        runner = FixtureRunner(original: original.path)
        environment = ManualRequeueAction.Environment(
            operations: try RepairOperationStore(root: root.appendingPathComponent("Journals")), access: RepairAccess(),
            stagingRoot: root.appendingPathComponent("Staging"), undoRoot: root.appendingPathComponent("Undo"),
            runner: runner, maxPolls: 1, pollInterval: .zero, writeProbe: { _ in false }, availableBytes: { _ in 1_000_000_000_000 })
    }
    func remove() { try? FileManager.default.removeItem(at: root) }
    func prepareAutomatic() async throws -> (FindingSnapshot, WatchedRootSnapshot) {
        var ready = finding
        ready.disposition = .actionable
        let watched = WatchedRootSnapshot(id: ready.rootIdentifier, path: root.path, displayName: "Fixture",
            enabled: true, extensions: ["mp4"], ignorePatterns: [], minimumStableAge: 0,
            automaticRequeueEnabled: true, baselineCompletedAt: Date().addingTimeInterval(-3600))
        try await repository.save(root: watched)
        try await repository.upsert(ready)
        return (ready, watched)
    }
}

private actor AutomaticPermission {
    var allowed = true
    func disable() { allowed = false }
}

private func sample(path: String, inode: UInt64, size: Int64, modified: Date) -> FindingSnapshot {
    FindingSnapshot(id: UUID(), canonicalPath: path, filename: "episode.mp4", rootIdentifier: UUID(), inode: inode,
        fileSize: size, modificationDate: modified, firstDetectedAt: Date().addingTimeInterval(-120), lastCheckedAt: Date(),
        providerState: "Permanent upload failure", confirmationCount: 2, attemptCount: 0, disposition: .existingNeedsReview)
}

private actor FixtureRunner: CommandRunning {
    enum Mode { case timeout, uploaded }
    let original: String
    var mode: Mode = .timeout
    var count = 0
    var finalAcknowledged = false
    var finalOverride: String?
    var finalThrows = false
    func acknowledgeFinalName() { finalAcknowledged = true }
    func setFinalName(output: String?, throwing: Bool = false) { finalOverride = output; finalThrows = throwing }
    init(original: String) { self.original = original }
    func setMode(_ value: Mode) { mode = value }
    func run(executable: URL, arguments: [String]) async throws -> CommandResult {
        count += 1
        if arguments.last == original, finalThrows { throw CocoaError(.fileReadUnknown) }
        if arguments.last == original, let finalOverride {
            return CommandResult(exitCode: 0, standardOutput: finalOverride, standardError: "")
        }
        if arguments.last == original && !finalAcknowledged {
            return CommandResult(exitCode: 0, standardOutput: "fileproviderItems = ({ isUploaded = 0; isDownloaded = 1; isSyncPaused = 0; isExcludedFromSync = 0; uploadingError = \"Error Domain=NSFileProviderErrorDomain Code=-2005\"; });", standardError: "")
        }
        if mode == .timeout { throw CocoaError(.fileReadUnknown) }
        return CommandResult(exitCode: 0, standardOutput: "fileproviderItems = ({ isUploaded = 1; isUploading = 0; itemIdentifier = retry1; });", standardError: "")
    }
}

/// Rewrites the file before answering, as an export finishing mid-check would.
private struct ReplacingRunner: CommandRunning {
    let file: URL
    func run(executable: URL, arguments: [String]) async throws -> CommandResult {
        try Data("an even newer export".utf8).write(to: file)
        return CommandResult(exitCode: 0, standardOutput: "fileproviderItems = ({ isUploaded = 1; isUploading = 0; });", standardError: "")
    }
}

private actor WaitingAction {
    var continuation: CheckedContinuation<Void, Never>?
    var count = 0
    var waiting: Bool { continuation != nil }
    func wait() async { count += 1; await withCheckedContinuation { continuation = $0 } }
    func release() { continuation?.resume(); continuation = nil }
}

private final class RecoveryScanWatcher: DirectoryWatching, @unchecked Sendable {
    func start(root: URL, handler: @escaping @Sendable (String) -> Void) throws {}
    func stop() {}
}
private final class RecoveryScanClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date = Date()
    var now: Date { lock.withLock { date } }
    func advance() { lock.withLock { date.addTimeInterval(61) } }
}

/// Closed when Fix checks first, open by the time it would publish.
private actor WriterOpensDuringPublication {
    private var calls = 0
    func open() -> Bool { calls += 1; return calls >= 2 }
}

private actor ReopenedWriter {
    private var calls = 0
    func open() -> Bool { calls += 1; return calls >= 3 }
}
