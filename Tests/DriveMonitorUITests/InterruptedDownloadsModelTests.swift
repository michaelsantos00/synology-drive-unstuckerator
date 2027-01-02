import Foundation
import Testing
import DriveMonitorCore
@testable import DriveMonitorUI

@Suite @MainActor struct InterruptedDownloadsModelTests {
    private func event(_ kind: ActivityKind, _ summary: String) -> ActivityEvent {
        ActivityEvent(id: UUID(), timestamp: Date(), kind: kind, summary: summary)
    }

    private func files(_ files: [(String, Bool)]) -> InterruptedDownloadsSnapshot {
        .init(files: files.map { .init(path: "/Drive/Shoot/\($0.0)", isDownloading: $0.1) })
    }

    @Test func menuSaysWhatIsDownloadedAgain() {
        let model = AppModel()
        #expect(model.interruptedDownloadsText == nil)
        model.applyInterruptedDownloads(files([("Reel.mov", false)]))
        #expect(model.interruptedDownloadsText == "“Reel.mov” will be downloaded again at a quiet moment. Synology Drive deleted the download halfway.")
        model.applyInterruptedDownloads(files([("Reel.mov", true)]))
        #expect(model.interruptedDownloadsText == "“Reel.mov” is being downloaded again. Synology Drive deleted the download halfway.")
        model.applyInterruptedDownloads(files([("A.mov", false), ("B.mov", true)]))
        #expect(model.interruptedDownloadsText == "2 files are being downloaded again. Synology Drive deleted the downloads halfway.")
        model.applyInterruptedDownloads(files([("A.mov", false), ("B.mov", false)]))
        #expect(model.interruptedDownloadsText == "2 files will be downloaded again at a quiet moment. Synology Drive deleted the downloads halfway.")
        model.applyInterruptedDownloads(files([(String(repeating: "Long name ", count: 12) + ".mov", true)]))
        #expect(MenuText.wrapped(model.interruptedDownloadsText ?? "").count <= 3)
        model.applyInterruptedDownloads(.init())
        #expect(model.interruptedDownloadsText == nil)
    }

    @Test func severalDownloadsEndInOneNotification() {
        let model = AppModel()
        var notices: [String] = []
        model.notifyAboutDownloads = { notices.append("\($0): \($1)") }
        model.desktopNotificationsEnabled = true
        model.applyInterruptedDownloads(files([("A.mov", false), ("B.mov", false)]))
        model.applyInterruptedDownloadActivity(event(.requeueStarted, "Synology Drive deleted the download of A."))
        model.applyInterruptedDownloadActivity(event(.recovery, "Downloaded A."))
        model.applyInterruptedDownloads(files([("B.mov", true)]))
        #expect(notices.isEmpty)
        model.applyInterruptedDownloadActivity(event(.recovery, "Downloaded B."))
        model.applyInterruptedDownloads(.init())
        model.applyInterruptedDownloads(.init())
        #expect(notices == ["Download finished: Downloaded 2 files."])
        notices = []
        model.applyInterruptedDownloadActivity(event(.recovery, "Downloaded C."))
        model.applyInterruptedDownloads(.init())
        // One that failed for good is told at once.
        model.applyInterruptedDownloadActivity(event(.requeueFailed, "D couldn’t be downloaded."))
        #expect(notices == ["Download finished: Downloaded C.", "Download stopped: D couldn’t be downloaded."])
        notices = []
        model.desktopNotificationsEnabled = false
        model.applyInterruptedDownloadActivity(event(.recovery, "Downloaded E."))
        model.applyInterruptedDownloads(.init())
        model.desktopNotificationsEnabled = true
        model.applyInterruptedDownloads(.init())
        #expect(notices.isEmpty)
        #expect(model.recentActivity.map(\.summary).contains("Synology Drive deleted the download of A."))
    }

    @Test func choicesReachTheService() async {
        var calls = 0
        var callbacks = MonitorCallbacks()
        callbacks.stopInterruptedDownloads = { calls += 1 }
        let model = AppModel(callbacks: callbacks), saved = UserDefaults.standard.object(forKey: AppModel.retriesInterruptedDownloadsKey)
        defer { UserDefaults.standard.set(saved, forKey: AppModel.retriesInterruptedDownloadsKey) }
        model.stopInterruptedDownloads()
        for _ in 0..<200 where calls == 0 { await Task.yield() }
        #expect(calls == 1)
        model.setRetriesInterruptedDownloads(false)
        #expect(!model.retriesInterruptedDownloads && !AppModel().retriesInterruptedDownloads)
        model.setRetriesInterruptedDownloads(true)
        #expect(model.retriesInterruptedDownloads && AppModel().retriesInterruptedDownloads)
    }
}
