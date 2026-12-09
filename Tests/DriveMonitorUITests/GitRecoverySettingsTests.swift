import Foundation
import Testing
import DriveMonitorCore
@testable import DriveMonitorUI

@Suite @MainActor struct GitRecoverySettingsTests {
    @Test func gitRecoverySettingsAreIndependentOfMediaAutoFix() async throws {
        var enabled = false
        var roots: [String] = []
        var callbacks = MonitorCallbacks()
        callbacks.loadGitRecovery = {
            GitSyncRecoverySnapshot(settings: GitSyncRecoverySettings(isEnabled: enabled, roots: roots), isWatching: enabled)
        }
        callbacks.setGitRecoveryEnabled = { value in
            enabled = value
            return GitSyncRecoverySnapshot(settings: GitSyncRecoverySettings(isEnabled: enabled, roots: roots), isWatching: enabled)
        }
        callbacks.addGitRecoveryRoot = { url in
            roots.append(url.path)
            return GitSyncRecoverySnapshot(settings: GitSyncRecoverySettings(isEnabled: enabled, roots: roots), isWatching: enabled)
        }
        let model = AppModel(callbacks: callbacks)
        await model.refreshGitRecovery()
        #expect(!model.gitRecovery.settings.isEnabled)
        model.setGitRecoveryEnabled(true)
        for _ in 0..<20 where !model.gitRecovery.settings.isEnabled { await Task.yield() }
        #expect(model.gitRecovery.settings.isEnabled)
        #expect(model.automaticRequeueEnabled == false)

        model.addGitRecoveryRoot(URL(fileURLWithPath: "/Volumes/1TB/Code"))
        for _ in 0..<20 where model.gitRecovery.settings.roots.isEmpty { await Task.yield() }
        #expect(model.gitRecovery.settings.roots == ["/Volumes/1TB/Code"])
        #expect(model.automaticRequeueEnabled == false)
    }

    @Test func gitRecoveryEventsStayOutOfTheFindingQueue() {
        let model = AppModel()
        model.desktopNotificationsEnabled = false
        let event = ActivityEvent(id: UUID(), timestamp: Date(), kind: .compatibility, findingID: nil,
                                  summary: "Git sync needs attention for a590.",
                                  details: "/tmp/repo/.git/objects/6a/a590: permission restore failed",
                                  result: "failed")
        model.applyGitRecoveryActivity(event)
        #expect(model.findings.isEmpty)
        #expect(model.recentActivity.map(\.id) == [event.id])
        model.applyGitRecoveryActivity(event)
        #expect(model.recentActivity.count == 1)
    }

    @Test func pickerAndDropSubmitEachBatchOnceAndReportCoverage() async throws {
        let a = URL(filePath: "/Volumes/Examples/Code", directoryHint: .isDirectory)
        let b = URL(filePath: "/Volumes/Examples/Projects", directoryHint: .isDirectory)
        let child = a.appending(path: "Library", directoryHint: .isDirectory)
        var batches: [[URL]] = []
        var callbacks = MonitorCallbacks()
        callbacks.addGitRecoveryFolders = { urls, exact in
            #expect(!exact)
            batches.append(urls)
            let addition = batches.count == 1
                ? GitFolderAddition(added: [a.path, b.path])
                : GitFolderAddition(covered: [a.path: a.path, child.path: a.path])
            return (.init(settings: .init(roots: [a.path, b.path])), addition)
        }
        let model = AppModel(pickGitFolders: { [a, b] }, callbacks: callbacks)
        model.chooseGitRecoveryFolder()
        #expect(model.savingGitRecovery)
        #expect(!model.addGitRecoveryFolders([child]))
        try await settleGitSave(model)
        #expect(model.gitFolderAddition?.added == [a.path, b.path])
        #expect(model.addGitRecoveryFolders([child, a]))
        #expect(model.gitFolderAddition == nil)
        try await settleGitSave(model)
        #expect(batches == [[a, b], [child, a]])
        #expect(model.gitFolderAddition?.covered == [a.path: a.path, child.path: a.path])
        #expect(!model.addGitRecoveryFolders([]))
    }

    @Test func choicesKeepRelativePathsAndAddOnlyUncoveredSelections() async throws {
        let folder = URL(filePath: "/Volumes/Private/Code", directoryHint: .isDirectory)
        let app = folder.appending(path: "Team/App", directoryHint: .isDirectory)
        let other = folder.appending(path: "Client/App", directoryHint: .isDirectory)
        let nested = app.appending(path: "Tools", directoryHint: .isDirectory)
        let found = GitRepositoryDiscoveryResult(repositories: [folder, other, app, nested], inaccessibleCount: 1, gitFileCount: 2)
        let search = GitRepositorySearch(folder: folder)
        await search.scan { _ in found }
        guard case .finished(let inaccessible, let pointers) = search.phase else {
            Issue.record("Expected partial search results.")
            return
        }
        #expect(inaccessible == 1 && pointers == 2)
        #expect(search.entries.map(\.relativePath) == [".", "Client/App", "Team/App", "Team/App/Tools"])

        var settings = GitSyncRecoverySettings(roots: [other.deletingLastPathComponent().path], repositories: [app.path])
        search.query = "app"
        #expect(search.matches.map(\.url) == [other, app, nested])
        search.selection.formUnion(search.availableMatches(in: settings))
        #expect(search.selection == [nested])
        search.query = "client/"
        #expect(search.availableMatches(in: settings).isEmpty)
        #expect(search.selectedRepositories(in: settings) == [nested])

        // A newly covered selection must not turn into a second individual authorization.
        settings.roots.append(nested.path)
        #expect(search.selectedRepositories(in: settings).isEmpty)
        settings.roots.removeLast()
        var callbacks = MonitorCallbacks()
        callbacks.addGitRecoveryFolders = { urls, exact in
            #expect(exact && urls == [nested])
            settings.repositories.append(contentsOf: urls.map(\.path))
            return (.init(settings: settings), .init(added: [nested.path]))
        }
        callbacks.removeGitRecoveryRepository = { path in
            settings.repositories.removeAll { $0 == path }
            return .init(settings: settings)
        }
        let model = AppModel(callbacks: callbacks)
        model.applyGitRecovery(.init(settings: settings))
        model.addGitRecoveryFolders(search.selectedRepositories(in: settings), repositoriesOnly: true)
        try await settleGitSave(model)
        #expect(model.gitRecovery.settings.repositories == [app.path, nested.path])
        #expect(!model.gitRecovery.settings.coversRepository(nested.appending(path: "NestedRepo").path))
        model.removeGitRecoveryRepository(nested.path)
        try await settleGitSave(model)
        #expect(model.gitRecovery.settings.repositories == [app.path])
        #expect(!model.gitRecovery.settings.coversRepository(nested.path))
    }

    @Test func cancelledSearchDiscardsEvenALateSuccessfulResult() async {
        let folder = URL(filePath: "/Volumes/Examples/Code", directoryHint: .isDirectory)
        let search = GitRepositorySearch(folder: folder)
        let pending = Task {
            await search.scan { _ in .init(repositories: [folder], inaccessibleCount: 0, gitFileCount: 0) }
        }
        pending.cancel()
        await pending.value
        #expect(search.entries.isEmpty)
        guard case .searching = search.phase else { Issue.record("Cancelled search published a result."); return }
    }

    @Test func emptyPartialScanAndUnreadableFolderHaveDifferentOutcomes() async {
        let folder = URL(filePath: "/Volumes/Examples/Code", directoryHint: .isDirectory)
        let empty = GitRepositorySearch(folder: folder)
        await empty.scan { _ in .init(repositories: [], inaccessibleCount: 2, gitFileCount: 3) }
        guard case .finished(let inaccessible, let pointers) = empty.phase else {
            Issue.record("An empty partial result should still report the skipped locations.")
            return
        }
        #expect(empty.entries.isEmpty && inaccessible == 2 && pointers == 3)
        let failed = GitRepositorySearch(folder: folder)
        await failed.scan { _ in throw CocoaError(.fileReadNoPermission) }
        guard case .failed(let message) = failed.phase else {
            Issue.record("An unreadable starting folder should explain the error.")
            return
        }
        #expect(!message.isEmpty && failed.entries.isEmpty)
    }

    @Test func staleRefreshCannotOverwriteNewerGitSettings() async throws {
        let (started, signal) = AsyncStream<Void>.makeStream()
        var oldLoad: CheckedContinuation<GitSyncRecoverySnapshot, Never>?
        var callbacks = MonitorCallbacks()
        callbacks.loadGitRecovery = {
            await withCheckedContinuation { continuation in
                oldLoad = continuation
                signal.yield()
                signal.finish()
            }
        }
        callbacks.setGitRecoveryEnabled = { enabled in .init(settings: .init(isEnabled: enabled)) }
        let model = AppModel(callbacks: callbacks)
        let refresh = Task { await model.refreshGitRecovery() }
        for await _ in started { break }
        model.setGitRecoveryEnabled(true)
        try await settleGitSave(model)
        oldLoad?.resume(returning: .init())
        await refresh.value
        #expect(model.gitRecovery.settings.isEnabled)
    }

    private func settleGitSave(_ model: AppModel) async throws {
        for _ in 0..<200 {
            if !model.savingGitRecovery { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("Git settings operation did not complete.")
    }
}
