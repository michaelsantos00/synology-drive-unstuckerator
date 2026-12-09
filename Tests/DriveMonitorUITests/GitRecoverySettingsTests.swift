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
}