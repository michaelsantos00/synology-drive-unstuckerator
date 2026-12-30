import Foundation
import Testing
import DriveMonitorCore
@testable import DriveMonitorUI

@Suite @MainActor struct EmptiedFilesModelTests {
    private let a = EmptiedFile(taskID: 1, itemID: 1, path: "/Drive/A.mov", inode: 1, size: 10, hash: "a", modified: Date(), isOnlineOnly: false)
    private let b = EmptiedFile(taskID: 1, itemID: 2, path: "/Drive/B.mov", inode: 2, size: 20, hash: "b", modified: Date(), isOnlineOnly: false)

    /// Watches one folder, has scanned it, and found no stuck uploads.
    private func healthyModel(_ change: (inout MonitorCallbacks) -> Void = { _ in }) async -> AppModel {
        let watched = WatchedRootSnapshot(id: UUID(), path: "/Drive", displayName: "Drive", enabled: true, extensions: ["mov"],
            ignorePatterns: [], minimumStableAge: 300, automaticRequeueEnabled: false)
        var callbacks = MonitorCallbacks()
        callbacks.loadRoots = { [watched] }
        callbacks.start = { _ in }
        callbacks.pause = { _ in }
        callbacks.scan = { [] }
        change(&callbacks)
        let model = AppModel(callbacks: callbacks); model.desktopNotificationsEnabled = false
        await model.restoreSavedMonitoring()
        model.applyEventUpdate([event(.scan, "Recent-file scan completed.")])
        return model
    }

    private func event(_ kind: ActivityKind, _ summary: String) -> ActivityEvent {
        ActivityEvent(id: UUID(), timestamp: Date(), kind: kind, summary: summary)
    }

    @Test func emptyFilesNeedAttentionUntilTheirRestoreStarts() async {
        let model = await healthyModel()
        #expect(model.badgeCount == 0 && model.statusTitle == "No stuck uploads found")
        model.applyEmptiedFiles(.init(files: [a, b]))
        #expect(model.status == .needsAttention && model.badgeCount == 2 && model.statusTitle == "2 files need attention")
        model.applyEmptiedFiles(.init(files: [a, b], activeID: a.id))
        #expect(model.status == .requeueing && model.badgeCount == 1 && model.statusTitle == "Restoring a file")
        model.applyEmptiedFiles(.init(files: [a, b], activeID: a.id, queued: [b.id]))
        #expect(model.badgeCount == 0 && model.statusTitle == "Restoring 2 files")
        // Nothing runs while the last restore can't be finished, so the one that waits for it isn't on its way.
        model.applyEmptiedFiles(.init(files: [b], queued: [b.id], unfinished: "An app has the old file open."))
        #expect(model.status == .needsAttention && model.badgeCount == 1 && model.statusTitle == "1 file needs attention")
        model.applyEmptiedFiles(.init(files: [b], ignored: [a]))
        #expect(model.badgeCount == 1 && model.statusTitle == "1 file needs attention")
        model.applyEmptiedFiles(.init(ignored: [a, b]))
        #expect(model.status == .healthy && model.badgeCount == 0)
    }

    @Test func choicesReachTheService() async {
        var calls: [String] = []
        let model = await healthyModel { callbacks in
            callbacks.restoreEmptiedFiles = { ids, source in calls.append("restore \(ids) \(source?.path ?? "-")") }
            callbacks.cancelEmptiedFileRestores = { ids in calls.append("cancel \(ids ?? [])") }
            callbacks.setEmptiedFilesIgnored = { isIgnored, ids in
                calls.append("ignore \(isIgnored) \(ids)")
                throw CocoaError(.fileWriteOutOfSpace)
            }
        }
        func settle(_ count: Int) async { for _ in 0..<200 where calls.count < count { await Task.yield() } }
        model.restoreEmptiedFiles(["1", "2"])
        await settle(1)
        model.restoreEmptiedFiles(["1"], from: URL(fileURLWithPath: "/Backup/A.mov"))
        await settle(2)
        model.cancelEmptiedFileRestores(["1"])
        await settle(3)
        model.cancelEmptiedFileRestores()
        await settle(4)
        #expect(model.lastErrorText == nil)
        model.setEmptiedFilesIgnored(true, ids: ["1"])
        await settle(5)
        for _ in 0..<200 where model.lastErrorText == nil { await Task.yield() }
        #expect(calls == ["restore [\"1\", \"2\"] -", "restore [\"1\"] /Backup/A.mov", "cancel [\"1\"]", "cancel []", "ignore true [\"1\"]"])
        #expect(model.lastErrorText == CocoaError(.fileWriteOutOfSpace).localizedDescription)
    }

    @Test func restoringSeveralFilesEndsInOneNotification() async {
        let model = await healthyModel()
        var notices: [String] = []
        model.notifyAboutEmptiedFiles = { notices.append("\($0): \($1)") }
        model.desktopNotificationsEnabled = true
        model.applyEmptiedFilesActivity(event(.findingConfirmed, "2 files are empty."))
        #expect(notices == ["Empty on this Mac: 2 files are empty."])
        notices = []
        model.applyEmptiedFiles(.init(files: [a, b], activeID: a.id, queued: [b.id]))
        model.applyEmptiedFilesActivity(event(.recovery, "Restored A."))
        model.applyEmptiedFiles(.init(files: [b], queued: [b.id]))
        model.applyEmptiedFiles(.init(files: [b], activeID: b.id))
        model.applyEmptiedFilesActivity(event(.recovery, "Restored B."))
        #expect(notices.isEmpty)
        model.applyEmptiedFiles(.init())
        model.applyEmptiedFiles(.init())
        #expect(notices == ["Restore finished: Restored 2 files."])
        notices = []
        // The next one counts from zero, and a failure or something to check is told at once.
        model.applyEmptiedFilesActivity(event(.requeueFailed, "B couldn’t be restored."))
        model.applyEmptiedFilesActivity(event(.recovery, "Restored A."))
        model.applyEmptiedFilesActivity(event(.findingDetected, "A temporary copy is still beside A."))
        model.applyEmptiedFiles(.init(files: [b]))
        #expect(notices == ["Restore stopped: B couldn’t be restored.", "A file needs a look: A temporary copy is still beside A.",
            "Restore finished: Restored A."])
        notices = []
        model.desktopNotificationsEnabled = false
        model.applyEmptiedFilesActivity(event(.recovery, "Restored B."))
        model.applyEmptiedFiles(.init())
        model.desktopNotificationsEnabled = true
        model.applyEmptiedFiles(.init())
        #expect(notices.isEmpty)
        #expect(model.recentActivity.prefix(3).map(\.summary) == ["Restored B.", "A temporary copy is still beside A.", "Restored A."])
    }
}
