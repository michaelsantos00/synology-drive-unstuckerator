import Foundation
import Testing
import DriveMonitorCore
@testable import DriveMonitorUI

@Suite @MainActor struct WelcomeTests {
    /// What stays between launches, and what the test looks at.
    @MainActor private final class Mac {
        var folders: [WatchedRootSnapshot] = []
        var usesGitSync = false
        var gitSyncError: String?
        var foldersCanBeLoaded = true
        var foldersCanBeSaved = true
        var dismissed = false
        var opened: [AppWindowID] = []

        /// The app before it has loaded anything.
        func start() -> AppModel {
            opened = []
            var callbacks = MonitorCallbacks()
            callbacks.loadRoots = {
                guard self.foldersCanBeLoaded else { throw CocoaError(.fileReadCorruptFile) }
                return self.folders
            }
            callbacks.saveRoots = { folders in
                guard self.foldersCanBeSaved else { throw CocoaError(.fileWriteOutOfSpace) }
                self.folders = folders
            }
            callbacks.start = { _ in }
            callbacks.loadGitRecovery = {
                GitSyncRecoverySnapshot(settings: GitSyncRecoverySettings(isEnabled: self.usesGitSync,
                    roots: self.usesGitSync ? ["/Volumes/Examples/Code"] : []), isWatching: self.usesGitSync,
                    lastError: self.gitSyncError)
            }
            callbacks.loadWelcomeDismissed = { self.dismissed }
            callbacks.saveWelcomeDismissed = { self.dismissed = $0 }
            let model = AppModel(callbacks: callbacks); model.desktopNotificationsEnabled = false
            model.windowPresenter = { self.opened.append($0) }
            return model
        }

        @discardableResult func launch() async -> AppModel {
            let model = start()
            await model.restoreSavedMonitoring()
            return model
        }
    }

    private static let folder = WatchedRootSnapshot(id: UUID(), path: "/fixture", displayName: "Fixture", enabled: true,
        extensions: ["mp4"], ignorePatterns: [], minimumStableAge: 300, automaticRequeueEnabled: false)

    @Test func opensAtLaunchUntilSomethingIsSetUpOrItWasClosed() async {
        let unused = Mac()
        let model = await unused.launch()
        #expect(unused.opened == [.welcome])
        model.welcomeClosed()
        await unused.launch()
        #expect(unused.opened.isEmpty)

        let watching = Mac(); watching.folders = [Self.folder]
        await watching.launch()
        #expect(watching.opened.isEmpty)
        let gitSync = Mac(); gitSync.usesGitSync = true
        await gitSync.launch()
        #expect(gitSync.opened.isEmpty)
    }

    @Test func opensAtLaunchWhenTheSavedFoldersCannotBeLoaded() async {
        let mac = Mac(); mac.usesGitSync = true; mac.dismissed = true; mac.foldersCanBeLoaded = false
        let model = await mac.launch()
        #expect(mac.opened == [.welcome])
        #expect(model.lastErrorText != nil)
    }

    @Test func openingTheAppAgainShowsItWhileNothingIsSetUp() async {
        let unused = Mac(); unused.dismissed = true
        await unused.launch().handleReopen()
        #expect(unused.opened == [.welcome])
        let gitSync = Mac(); gitSync.usesGitSync = true
        await gitSync.launch().handleReopen()
        #expect(gitSync.opened == [.activity])
    }

    @Test func closingItCountsOnlyAsADecisionAgainstSettingUp() async throws {
        let quitting = Mac()
        let quit = await quitting.launch()
        quit.isQuitting = true
        quit.welcomeClosed()
        #expect(!quitting.dismissed)

        let starting = Mac()
        starting.start().welcomeClosed()
        #expect(!starting.dismissed)

        let watching = Mac(); watching.folders = [Self.folder]
        await watching.launch().welcomeClosed()
        #expect(!watching.dismissed)

        let unreadable = Mac(); unreadable.foldersCanBeLoaded = false
        let failed = await unreadable.launch()
        failed.dismissError()
        failed.welcomeClosed()
        #expect(!unreadable.dismissed)
    }

    @Test func closingItNextToAnUnrelatedErrorCounts() async {
        let mac = Mac(); mac.gitSyncError = "The Git Sync settings can't be read."
        let model = await mac.launch()
        #expect(mac.opened == [.welcome] && model.lastErrorText == mac.gitSyncError)
        model.welcomeClosed()
        await mac.launch()
        #expect(mac.opened.isEmpty)
    }

    @Test func choosingAFolderTakesBackAnEarlierDecision() async throws {
        let folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("welcome-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let refused = Mac(); refused.dismissed = true
        let refusing = await refused.launch()
        refusing.addRoot(folder.appendingPathComponent("missing"))
        #expect(refusing.lastErrorText != nil && !refusing.savingConfiguration)
        refusing.welcomeClosed()
        #expect(!refused.dismissed)

        let mac = Mac(); mac.dismissed = true; mac.foldersCanBeSaved = false
        let model = await mac.launch()
        model.addRoot(folder)
        #expect(model.savingConfiguration)
        model.welcomeClosed()
        #expect(!mac.dismissed) // closed while the folder is being saved
        while model.savingConfiguration { await Task.yield() }
        #expect(model.lastErrorText != nil)
        model.welcomeClosed()
        #expect(!mac.dismissed) // closed beside the error
        await mac.launch()
        #expect(mac.opened == [.welcome])

        mac.foldersCanBeSaved = true
        let retried = await mac.launch()
        retried.addRoot(folder)
        while retried.savingConfiguration { await Task.yield() }
        retried.welcomeClosed()
        #expect(!mac.dismissed && mac.folders.map(\.path) == [folder.path])
        await mac.launch()
        #expect(mac.opened.isEmpty)
    }
}
