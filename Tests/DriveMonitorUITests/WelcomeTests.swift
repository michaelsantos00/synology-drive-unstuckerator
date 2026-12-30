import Foundation
import Testing
import DriveMonitorCore
@testable import DriveMonitorUI

@Suite @MainActor struct WelcomeTests {
    private final class Record {
        var opened: [AppWindowID] = []
        var dismissals = 0
    }

    private func launch(watching: Bool = false, gitSync: Bool = false, dismissed: Bool = false,
                        fails: Bool = false) async -> (model: AppModel, record: Record) {
        let record = Record()
        let root = WatchedRootSnapshot(id: UUID(), path: "/fixture", displayName: "Fixture", enabled: true, extensions: ["mp4"],
            ignorePatterns: [], minimumStableAge: 300, automaticRequeueEnabled: false)
        var callbacks = MonitorCallbacks()
        callbacks.loadRoots = {
            if fails { throw CocoaError(.fileReadCorruptFile) }
            return watching ? [root] : []
        }
        callbacks.start = { _ in }
        callbacks.loadGitRecovery = {
            GitSyncRecoverySnapshot(settings: GitSyncRecoverySettings(isEnabled: gitSync, roots: gitSync ? ["/Volumes/Examples/Code"] : []),
                                    isWatching: gitSync)
        }
        callbacks.loadWelcomeDismissed = { dismissed }
        callbacks.saveWelcomeDismissed = { record.dismissals += 1 }
        let model = AppModel(callbacks: callbacks); model.desktopNotificationsEnabled = false
        model.windowPresenter = { record.opened.append($0) }
        await model.restoreSavedMonitoring()
        return (model, record)
    }

    @Test func opensAtLaunchUntilSomethingIsSetUpOrItWasClosed() async {
        #expect(await launch().record.opened == [.welcome])
        #expect(await launch(watching: true).record.opened.isEmpty)
        #expect(await launch(gitSync: true).record.opened.isEmpty)
        #expect(await launch(dismissed: true).record.opened.isEmpty)
    }

    @Test func opensAtLaunchWhenTheSavedFoldersCannotBeLoaded() async {
        let (model, record) = await launch(gitSync: true, dismissed: true, fails: true)
        #expect(record.opened == [.welcome])
        #expect(model.lastErrorText != nil)
    }

    @Test func openingTheAppAgainShowsItWhileNothingIsSetUp() async {
        let unused = await launch(dismissed: true)
        unused.model.handleReopen()
        #expect(unused.record.opened == [.welcome])
        let gitSync = await launch(gitSync: true)
        gitSync.model.handleReopen()
        #expect(gitSync.record.opened == [.activity])
    }

    @Test func closingItIsRememberedUnlessAFolderIsWatchedOrTheAppQuits() async {
        let closed = await launch()
        closed.model.welcomeClosed()
        #expect(closed.record.dismissals == 1)
        let watching = await launch(watching: true)
        watching.model.welcomeClosed()
        #expect(watching.record.dismissals == 0)
        let quitting = await launch()
        quitting.model.isQuitting = true
        quitting.model.welcomeClosed()
        #expect(quitting.record.dismissals == 0)
    }
}
