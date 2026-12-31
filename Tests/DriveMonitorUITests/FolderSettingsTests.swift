import Foundation
import Testing
import DriveMonitorCore
@testable import DriveMonitorUI

@Suite @MainActor struct FolderSettingsTests {
    @Test func allTypesAppliesOnlyToSelectedFolderAndSurvivesRelaunchAndRevert() async throws {
        let fixture = try FolderFixture(); defer { fixture.remove() }
        var first = fixture.root("Media"); first.extensions = ["mp4", "psb"]
        let second = fixture.root("Other")
        let repository = try FindingRepository(inMemory: true)
        try await repository.replaceRoots([first, second])
        var scans = 0
        var cb = callbacks(repository)
        cb.scan = { scans += 1; return try await repository.findings(matching: nil) }
        let model = AppModel(callbacks: cb)
        await model.restoreSavedMonitoring()
        model.selectSettingsRoot(first.id)
        #expect(!model.checkAllFileTypes && !model.hasPendingFolderSettings)
        model.checkAllFileTypes = true
        #expect(model.hasPendingFolderSettings)
        model.selectSettingsRoot(first.id) // Revert the draft.
        #expect(!model.checkAllFileTypes && !model.hasPendingFolderSettings)
        model.checkAllFileTypes = true
        let scansBeforeApplying = scans
        model.applyRootSettings()
        try await settle(model)
        #expect(!model.hasPendingFolderSettings)
        #expect(scans > scansBeforeApplying)
        let saved = try await repository.roots()
        #expect(saved.first { $0.id == first.id }?.checksAllFileTypes == true)
        #expect(saved.first { $0.id == second.id } == second)
        let reopened = AppModel(callbacks: cb)
        await reopened.restoreSavedMonitoring()
        reopened.selectSettingsRoot(first.id)
        #expect(reopened.checkAllFileTypes && !reopened.hasPendingFolderSettings)
        #expect(reopened.customExtensionsText == "mp4, psb")
        reopened.selectSettingsRoot(second.id)
        #expect(!reopened.checkAllFileTypes)
        reopened.selectSettingsRoot(first.id)
        reopened.checkAllFileTypes = false
        reopened.applyRootSettings()
        try await settle(reopened)
        #expect(try await repository.roots().first { $0.id == first.id } == first)
    }

    @Test func allTypesCanBeSavedWithoutAnySelectedExtensions() async throws {
        let fixture = try FolderFixture(); defer { fixture.remove() }
        let root = fixture.root("Media")
        let repository = try FindingRepository(inMemory: true)
        try await repository.save(root: root)
        let model = AppModel(callbacks: callbacks(repository))
        await model.restoreSavedMonitoring()
        model.selectSettingsRoot(root.id)
        model.enabledFormatPresets = []
        model.customExtensionsText = ""
        model.checkAllFileTypes = true
        model.applyRootSettings()
        try await settle(model)
        #expect(model.lastErrorText == nil)
        #expect(try await repository.roots().first?.extensions == ["*"])
        model.checkAllFileTypes = false
        model.applyRootSettings()
        #expect(model.lastErrorText != nil) // Empty selected-types coverage is still refused.
    }

    @Test func droppedFolderOutsideSynologyDriveIsRefused() async throws {
        let fixture = try FolderFixture(); defer { fixture.remove() }
        let original = fixture.root("Media", automatic: false)
        let repository = try FindingRepository(inMemory: true)
        try await repository.save(root: original)
        let model = AppModel(folderRejection: { $0.lastPathComponent == "Downloads" ? "Choose a folder inside Synology Drive." : nil },
                             callbacks: callbacks(repository))
        model.desktopNotificationsEnabled = false
        await model.restoreSavedMonitoring()
        let outside = fixture.url.appendingPathComponent("Downloads")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        model.addRoot(outside) // the path drag and drop takes
        try await settle(model)
        #expect(model.watchedRoots == [original])
        #expect(model.lastErrorText == "Choose a folder inside Synology Drive.")
    }

    @Test func addingFolderPreservesExistingRulesPermissionAndRelaunch() async throws {
        let fixture = try FolderFixture(); defer { fixture.remove() }
        let original = fixture.root("Media", automatic: true)
        let repository = try FindingRepository(inMemory: true)
        try await repository.save(root: original)
        let callbacks = callbacks(repository)
        let model = AppModel(callbacks: callbacks); model.desktopNotificationsEnabled = false
        await model.restoreSavedMonitoring()
        // A draft for the existing folder must not become the new folder's policy.
        model.minimumStableAge = 912
        model.addRoot(fixture.url.appendingPathComponent("Other"))
        try await settle(model)
        #expect(model.watchedRoots.first(where: { $0.id == original.id }) == original)
        let added = try #require(model.watchedRoots.first(where: { $0.id != original.id }))
        #expect(!added.automaticRequeueEnabled && added.baselineCompletedAt == nil)
        #expect(added.minimumStableAge == 300)
        #expect(Set(added.extensions) == Set(FileFormatCatalog.presets[0].extensions))
        #expect(model.automaticRequeueEnabled)
        #expect(model.editingRootID == added.id)
        let reopened = AppModel(callbacks: callbacks); reopened.desktopNotificationsEnabled = false
        await reopened.restoreSavedMonitoring()
        #expect(Set(reopened.watchedRoots.map(\.id)) == Set([original.id, added.id]))
        #expect(reopened.watchedRoots.first(where: { $0.id == original.id }) == original)
        reopened.setAutomaticRequeueEnabled(true, rootID: added.id)
        #expect(!reopened.savingAutomaticSetting)
        #expect(reopened.lastErrorText?.contains("Review") == true)
    }

    @Test func addingFolderPreservesPause() async throws {
        let fixture = try FolderFixture(); defer { fixture.remove() }
        let repository = try FindingRepository(inMemory: true)
        try await repository.save(root: fixture.root("Media"))
        var observedPause: Bool?
        var cb = callbacks(repository)
        cb.startPaused = { _, paused in observedPause = paused }
        cb.loadMonitoringPaused = { true }
        let model = AppModel(callbacks: cb)
        await model.restoreSavedMonitoring()
        model.addRoot(fixture.url.appendingPathComponent("Other"))
        try await settle(model)
        #expect(observedPause == true && model.isPaused && !model.monitoringEnabled)
    }

    @Test func firstAddedFolderStartsMonitoringWithoutAutomaticPermission() async throws {
        let fixture = try FolderFixture(); defer { fixture.remove() }
        let repository = try FindingRepository(inMemory: true)
        var observedPause: Bool?
        var cb = callbacks(repository)
        cb.startPaused = { _, paused in observedPause = paused }
        let model = AppModel(callbacks: cb)
        await model.restoreSavedMonitoring()
        model.addRoot(fixture.url.appendingPathComponent("Media"))
        try await settle(model)
        #expect(observedPause == false && model.monitoringEnabled && !model.needsRootConfirmation)
        #expect(!model.automaticRequeueEnabled)
    }

    @Test func failedAdditionDoesNotLoseExistingFoldersOrDraft() async throws {
        let fixture = try FolderFixture(); defer { fixture.remove() }
        let original = fixture.root("Media")
        let repository = try FindingRepository(inMemory: true)
        try await repository.save(root: original)
        var cb = callbacks(repository)
        cb.saveRoots = { _ in throw CocoaError(.fileWriteOutOfSpace) }
        let model = AppModel(callbacks: cb)
        await model.restoreSavedMonitoring()
        model.minimumStableAge = 912
        model.addRoot(fixture.url.appendingPathComponent("Other"))
        try await settle(model)
        #expect(model.watchedRoots == [original])
        #expect(try await repository.roots() == [original])
        #expect(model.editingRootID == original.id && model.hasPendingFolderSettings)
        #expect(model.isPaused && model.lastErrorText != nil)
    }

    @Test(arguments: [SavedPart.repairs, .files, .folders]) func aFolderAddedAfterAFailedLaunchJoinsTheSavedOnes(_ part: SavedPart) async throws {
        let fixture = try FolderFixture(); defer { fixture.remove() }
        let saved = [fixture.root("Media", automatic: true), fixture.root("Other")]
        let repository = try FindingRepository(inMemory: true)
        try await repository.replaceRoots(saved)
        let launch = FailingLaunch(part)
        let model = launch.model(callbacks(repository))
        let added = fixture.url.appendingPathComponent("MediaExtra")
        model.addRoot(added)
        #expect(!model.savingConfiguration) // nothing is loaded yet
        await model.restoreSavedMonitoring()
        #expect(model.needsRootConfirmation && model.watchedRoots.isEmpty)
        #expect(model.lastErrorText?.contains("saved folders") == true)

        model.addRoot(added)
        try await settle(model)
        #expect(try await repository.roots() == saved) // still unreadable, so nothing may be saved
        #expect(model.needsRootConfirmation && !model.isRestoring && model.lastErrorText?.contains("nothing was changed") == true)

        launch.unreadable = nil
        model.addRoot(added)
        #expect(model.isRestoring && model.savingConfiguration)
        try await settle(model)
        let stored = try await repository.roots()
        #expect(stored.count == 3 && saved.allSatisfy(stored.contains))
        #expect(Set(model.watchedRoots.map(\.id)) == Set(stored.map(\.id)))
        #expect(model.watchedRoots.first { $0.id == model.editingRootID }?.path == added.path)
        #expect(launch.started.map(\.paused) == [false] && launch.started.last?.roots.count == 3)
        #expect(model.automaticRequeueEnabled && model.monitoringEnabled && model.lastErrorText == nil)
        // A repair that runs by now would look interrupted, and what is loaded late is history, not news.
        #expect(launch.repairsRestored == 1 && launch.loadedAsNews == 0)
    }

    @Test(arguments: ["Other", "Media/Nested", ""]) func choosingASavedFolderAfterAFailedLaunchBringsThemBack(_ choice: String) async throws {
        let fixture = try FolderFixture(); defer { fixture.remove() }
        let saved = [fixture.root("Media", automatic: true), fixture.root("Other")]
        try FileManager.default.createDirectory(at: fixture.url.appendingPathComponent("Media/Nested"), withIntermediateDirectories: true)
        let repository = try FindingRepository(inMemory: true)
        try await repository.replaceRoots(saved)
        let launch = FailingLaunch(.files); launch.paused = true
        launch.foldersCanBeSaved = false // Nothing changes, so nothing needs to be saved.
        let model = launch.model(callbacks(repository))
        await model.restoreSavedMonitoring()
        launch.unreadable = nil
        model.addRoot(choice.isEmpty ? fixture.url : fixture.url.appendingPathComponent(choice))
        try await settle(model)
        #expect(try await repository.roots() == saved)
        #expect(model.watchedRoots == saved && !model.needsRootConfirmation && model.lastErrorText == nil)
        #expect(launch.started.map(\.paused) == [true] && launch.started.last?.roots == saved)
        #expect(launch.paused && model.isPaused && !model.monitoringEnabled) // paused before, and still
    }

    @Test func savedFoldersStayWhenAFolderAddedAfterAFailedLaunchCannotBeSaved() async throws {
        let fixture = try FolderFixture(); defer { fixture.remove() }
        let saved = [fixture.root("Media", automatic: true), fixture.root("Other")]
        let repository = try FindingRepository(inMemory: true)
        try await repository.replaceRoots(saved)
        let launch = FailingLaunch(.files); launch.foldersCanBeSaved = false
        let model = launch.model(callbacks(repository))
        await model.restoreSavedMonitoring()
        launch.unreadable = nil
        let added = fixture.url.appendingPathComponent("MediaExtra")
        model.addRoot(added)
        try await settle(model)
        #expect(model.watchedRoots == saved && !model.needsRootConfirmation)
        #expect(model.isPaused && model.lastErrorText != nil && launch.started.isEmpty)
        launch.foldersCanBeSaved = true
        model.addRoot(added)
        try await settle(model)
        let stored = try await repository.roots()
        #expect(stored.count == 3 && saved.allSatisfy(stored.contains))
    }

    @Test func theFirstFolderEverAddedAfterAFailedLaunchIsWatched() async throws {
        let fixture = try FolderFixture(); defer { fixture.remove() }
        let repository = try FindingRepository(inMemory: true)
        let launch = FailingLaunch(.folders)
        let model = launch.model(callbacks(repository))
        await model.restoreSavedMonitoring()
        launch.unreadable = nil
        model.addRoot(fixture.url.appendingPathComponent("Media"))
        try await settle(model)
        #expect(try await repository.roots().map(\.displayName) == ["Media"])
        #expect(launch.started.map(\.paused) == [false] && model.monitoringEnabled && !model.needsRootConfirmation)
    }

    @Test func unreadableHistoryDoesNotKeepFoldersFromBeingWatched() async throws {
        let fixture = try FolderFixture(); defer { fixture.remove() }
        let saved = [fixture.root("Media", automatic: true), fixture.root("Other")]
        let repository = try FindingRepository(inMemory: true)
        try await repository.replaceRoots(saved)
        let launch = FailingLaunch(.history)
        let model = launch.model(callbacks(repository))
        await model.restoreSavedMonitoring()
        #expect(model.watchedRoots == saved && launch.started.map(\.paused) == [false])
        #expect(model.monitoringEnabled && !model.isPaused && model.lastScanDate != nil)
        #expect(model.recentActivity.filter { $0.summary == "Earlier activity could not be loaded." }.count == 1)
    }

    @Test func duplicateNestedAncestorAndAliasFoldersAreRejected() async throws {
        let fixture = try FolderFixture(); defer { fixture.remove() }
        let original = fixture.root("Media")
        let repository = try FindingRepository(inMemory: true)
        try await repository.save(root: original)
        let alias = fixture.url.appendingPathComponent("Alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: URL(fileURLWithPath: original.path))
        let nested = URL(fileURLWithPath: original.path).appendingPathComponent("Nested")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let model = AppModel(callbacks: callbacks(repository))
        await model.restoreSavedMonitoring()
        for url in [URL(fileURLWithPath: original.path), nested, fixture.url, alias] {
            model.addRoot(url)
            #expect(!model.savingConfiguration)
            #expect(model.watchedRoots == [original])
            #expect(model.lastErrorText != nil)
        }
        #expect(try await repository.roots() == [original])
        // Similar prefixes do not mean one folder contains the other.
        model.addRoot(fixture.url.appendingPathComponent("MediaExtra"))
        try await settle(model)
        #expect(model.watchedRoots.count == 2 && model.lastErrorText == nil)
    }

    @Test func cancelledFolderPickerLeavesConfigurationAlone() async throws {
        let fixture = try FolderFixture(); defer { fixture.remove() }
        let original = fixture.root("Media")
        let repository = try FindingRepository(inMemory: true)
        try await repository.save(root: original)
        let model = AppModel(pickFolder: { nil }, callbacks: callbacks(repository))
        await model.restoreSavedMonitoring()
        model.addFolder()
        #expect(model.watchedRoots == [original] && !model.savingConfiguration)
    }

    @Test func enablingOneFolderAfterRevocationDoesNotRestoreOtherOptIns() async throws {
        let fixture = try FolderFixture(); defer { fixture.remove() }
        let first = fixture.root("Media", automatic: true)
        let second = fixture.root("Other", automatic: true)
        let repository = try FindingRepository(inMemory: true)
        try await repository.replaceRoots([first, second])
        var revoked = true
        var cb = callbacks(repository)
        cb.loadAutomaticRevocation = { revoked }
        cb.saveAutomaticRevocation = { revoked = $0 }
        let model = AppModel(callbacks: cb)
        await model.restoreSavedMonitoring()
        model.setAutomaticRequeueEnabled(true, rootID: second.id)
        try await settle(model)
        let saved = try await repository.roots()
        #expect(saved.first(where: { $0.id == first.id })?.automaticRequeueEnabled == false)
        #expect(saved.first(where: { $0.id == second.id })?.automaticRequeueEnabled == true)
        #expect(!revoked && model.automaticRequeueEnabled)
    }

    @Test func folderOptOutSaveFailureRemainsRevokedAfterRelaunch() async throws {
        let fixture = try FolderFixture(); defer { fixture.remove() }
        let first = fixture.root("Media", automatic: true)
        let second = fixture.root("Other", automatic: true)
        let repository = try FindingRepository(inMemory: true)
        try await repository.replaceRoots([first, second])
        var revoked = false
        var cb = callbacks(repository)
        cb.loadAutomaticRevocation = { revoked }
        cb.saveAutomaticRevocation = { revoked = $0 }
        cb.saveRoots = { _ in throw CocoaError(.fileWriteOutOfSpace) }
        let model = AppModel(callbacks: cb)
        await model.restoreSavedMonitoring()
        model.setAutomaticRequeueEnabled(false, rootID: first.id)
        try await settle(model)
        #expect(revoked && !model.automaticRequeueEnabled && model.isPaused)
        let reopened = AppModel(callbacks: cb)
        await reopened.restoreSavedMonitoring()
        #expect(!reopened.automaticRequeueEnabled)
    }

    @Test func folderOptOutKeepsOtherAuthorizedFoldersEnabledAfterSuccessfulSave() async throws {
        let fixture = try FolderFixture(); defer { fixture.remove() }
        let first = fixture.root("Media", automatic: true)
        let second = fixture.root("Other", automatic: true)
        let repository = try FindingRepository(inMemory: true)
        try await repository.replaceRoots([first, second])
        var revoked = false
        var cb = callbacks(repository)
        cb.loadAutomaticRevocation = { revoked }
        cb.saveAutomaticRevocation = { revoked = $0 }
        let model = AppModel(callbacks: cb)
        await model.restoreSavedMonitoring()
        model.setAutomaticRequeueEnabled(false, rootID: first.id)
        try await settle(model)
        #expect(!revoked && model.automaticRequeueEnabled)
        #expect(model.watchedRoots.first(where: { $0.id == first.id })?.automaticRequeueEnabled == false)
        #expect(model.watchedRoots.first(where: { $0.id == second.id })?.automaticRequeueEnabled == true)
    }

    @Test func applyingRulesOnlyChangesSelectedFolder() async throws {
        let fixture = try FolderFixture(); defer { fixture.remove() }
        let first = fixture.root("Media")
        let second = fixture.root("Other")
        let repository = try FindingRepository(inMemory: true)
        try await repository.replaceRoots([first, second])
        let model = AppModel(callbacks: callbacks(repository))
        await model.restoreSavedMonitoring()
        model.selectSettingsRoot(second.id)
        #expect(!model.hasPendingFolderSettings)
        model.minimumStableAge = 912
        #expect(model.hasPendingFolderSettings)
        model.applyRootSettings()
        try await settle(model)
        #expect(!model.hasPendingFolderSettings)
        #expect(model.watchedRoots.first(where: { $0.id == first.id }) == first)
        #expect(try await repository.roots().first(where: { $0.id == second.id })?.minimumStableAge == 912)
        model.selectSettingsRoot(first.id)
        #expect(model.minimumStableAge == first.minimumStableAge)
    }

    @Test func setupReviewIsSpecificToSelectedFolder() async throws {
        let fixture = try FolderFixture(); defer { fixture.remove() }
        var first = fixture.root("Media"); first.baselineCompletedAt = nil
        var second = fixture.root("Other"); second.baselineCompletedAt = nil
        let repository = try FindingRepository(inMemory: true)
        try await repository.replaceRoots([first, second])
        let model = AppModel(callbacks: callbacks(repository))
        await model.restoreSavedMonitoring()
        model.acknowledgeBaseline(rootID: second.id)
        try await settle(model)
        let saved = try await repository.roots()
        #expect(saved.first(where: { $0.id == first.id })?.baselineCompletedAt == nil)
        #expect(saved.first(where: { $0.id == second.id })?.baselineCompletedAt != nil)
    }

    @Test func removingFolderPreservesFilesHistoryAndSurvivesRelaunch() async throws {
        let fixture = try FolderFixture(); defer { fixture.remove() }
        let first = fixture.root("Media", automatic: true)
        let second = fixture.root("Other")
        let file = URL(fileURLWithPath: first.path).appendingPathComponent("kept.mp4")
        try Data("keep these bytes".utf8).write(to: file)
        let finding = FindingSnapshot(id: UUID(), canonicalPath: file.path, filename: file.lastPathComponent,
            rootIdentifier: first.id, fileSize: 15, modificationDate: Date(), firstDetectedAt: Date(), lastCheckedAt: Date(),
            providerState: "Recovery pending", confirmationCount: 2, attemptCount: 1, disposition: .recoveryRequired)
        let repository = try FindingRepository(inMemory: true)
        try await repository.replaceRoots([first, second]); try await repository.upsert(finding)
        let cb = callbacks(repository)
        let model = AppModel(callbacks: cb)
        await model.restoreSavedMonitoring()
        model.selectSettingsRoot(first.id)
        model.removeRoot(first.id)
        try await settle(model)
        #expect(model.watchedRoots == [second] && model.editingRootID == second.id)
        #expect(!model.automaticRequeueEnabled)
        #expect(try Data(contentsOf: file) == Data("keep these bytes".utf8))
        #expect(try await repository.finding(id: finding.id) == finding)
        let reopened = AppModel(callbacks: cb)
        await reopened.restoreSavedMonitoring()
        #expect(reopened.watchedRoots == [second] && reopened.findings.contains(finding))
        reopened.removeRoot(second.id)
        #expect(reopened.watchedRoots == [second] && !reopened.savingConfiguration)
    }

    private func callbacks(_ repository: FindingRepository) -> MonitorCallbacks {
        var cb = MonitorCallbacks()
        cb.loadRoots = { try await repository.roots() }
        cb.loadFindings = { try await repository.findings(matching: nil) }
        cb.saveRoots = { try await repository.replaceRoots($0) }
        cb.saveRoot = { try await repository.save(root: $0) }
        cb.startPaused = { _, _ in }
        cb.pause = { _ in }
        cb.scan = { try await repository.findings(matching: nil) }
        return cb
    }
    private func settle(_ model: AppModel) async throws {
        for _ in 0..<200 {
            if !model.savingConfiguration && !model.savingAutomaticSetting && !model.changingMonitoring
                && !model.acknowledgingBaseline && !model.isScanning { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("Settings operation did not complete.")
    }
}

enum SavedPart { case repairs, files, history, folders }

/// A launch at which one saved part can't be read until the test says so, and what the app did about it.
@MainActor private final class FailingLaunch {
    var unreadable: SavedPart?
    var foldersCanBeSaved = true
    var paused = false
    private(set) var repairsRestored = 0
    private(set) var loadedAsNews = 0
    private(set) var started: [(roots: [WatchedRootSnapshot], paused: Bool)] = []
    private weak var model: AppModel?
    init(_ unreadable: SavedPart) { self.unreadable = unreadable }

    func model(_ base: MonitorCallbacks) -> AppModel {
        func read(_ part: SavedPart) throws { if unreadable == part { throw CocoaError(.fileReadCorruptFile) } }
        var cb = base
        cb.restoreOperations = { try read(.repairs); self.repairsRestored += 1 }
        cb.loadFindings = {
            try read(.files)
            if self.model?.isRestoring != true { self.loadedAsNews += 1 }
            return try await base.loadFindings?() ?? []
        }
        cb.loadEvents = { try read(.history); return [] }
        cb.loadRoots = { try read(.folders); return try await base.loadRoots?() ?? [] }
        cb.saveRoots = {
            guard self.foldersCanBeSaved else { throw CocoaError(.fileWriteOutOfSpace) }
            try await base.saveRoots?($0)
        }
        cb.startPaused = { self.started.append(($0, $1)) }
        cb.loadMonitoringPaused = { self.paused }
        cb.saveMonitoringPaused = { self.paused = $0 }
        let model = AppModel(callbacks: cb); model.desktopNotificationsEnabled = false
        self.model = model
        return model
    }
}

private struct FolderFixture {
    let url: URL
    init() throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("folder-settings-\(UUID())").resolvingSymlinksInPath()
        for name in ["Media", "Other", "MediaExtra"] {
            try FileManager.default.createDirectory(at: url.appendingPathComponent(name), withIntermediateDirectories: true)
        }
    }
    func root(_ name: String, automatic: Bool = false) -> WatchedRootSnapshot {
        WatchedRootSnapshot(id: UUID(), path: url.appendingPathComponent(name).path, displayName: name,
            enabled: true, extensions: ["mp4"], ignorePatterns: ["*_segment_*"], minimumStableAge: 300,
            automaticRequeueEnabled: automatic, baselineCompletedAt: Date().addingTimeInterval(-3600))
    }
    func remove() { try? FileManager.default.removeItem(at: url) }
}
