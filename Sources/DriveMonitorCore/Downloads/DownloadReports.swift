import Foundation

/// A download as macOS reports it, the same way Finder gets to know about it.
struct ReportedDownload: Equatable, Sendable, Identifiable {
    enum End: Equatable, Sendable {
        /// It came to its end. That doesn't mean the file is here.
        case finished
        /// Someone stopped it, in Finder for example.
        case canceled
    }

    var id: UUID
    var path: String
    var total: Int64
    /// What had arrived when this was last asked. At the end macOS reports everything as done, however far it got.
    var received: Int64
    var end: End?
}

/// Listens to the progress macOS publishes for downloads. It goes only to those who listen at the file or at the folder it's
/// directly in.
@MainActor
final class DownloadReports {
    private var subscriptions: [String: Any] = [:]
    private var running: [UUID: (progress: Progress, folder: String)] = [:]
    private var reports: [UUID: ReportedDownload] = [:]

    nonisolated init() {}

    /// Listens at these folders and no others. Downloads that are already running are reported as well.
    func listen(at folders: Set<String>) async {
        for (folder, subscription) in subscriptions where !folders.contains(folder) {
            // macOS then reports an end for each of these downloads, although they go on.
            for (id, download) in running where download.folder == folder { (running[id], reports[id]) = (nil, nil) }
            subscriptions[folder] = nil
            Progress.removeSubscriber(subscription)
        }
        for (index, folder) in folders.subtracting(subscriptions.keys).enumerated() {
            // It can be thousands of folders, and this is the main thread.
            if index > 0, index.isMultiple(of: 100) { await Task.yield() }
            subscriptions[folder] = Progress.addSubscriber(forFileURL: URL(fileURLWithPath: folder, isDirectory: true)) { [weak self] progress in
                // Both blocks are called on the main thread, as Foundation documents.
                guard let id = MainActor.assumeIsolated({ self?.began(progress, in: folder) }) else { return nil }
                return { MainActor.assumeIsolated { self?.ended(id) } }
            }
        }
    }

    /// Every download that is running, and once each that ended since the last call.
    func current() -> [ReportedDownload] {
        for (id, download) in running {
            reports[id]?.total = download.progress.totalUnitCount
            reports[id]?.received = download.progress.completedUnitCount
        }
        defer { reports = reports.filter { $0.value.end == nil } }
        return Array(reports.values)
    }

    /// Stops a download as the button in Finder does.
    func stop(_ id: ReportedDownload.ID) { running[id]?.progress.cancel() }

    private func began(_ progress: Progress, in folder: String) -> UUID? {
        // These have to be read from `userInfo`. For a progress from another process the properties of the same name stay empty.
        let info = progress.userInfo
        let kind = info[.fileOperationKindKey]
        guard (kind as? Progress.FileOperationKind)?.rawValue ?? kind as? String == Progress.FileOperationKind.downloading.rawValue,
              let url = info[.fileURLKey] as? URL else { return nil }
        let id = UUID()
        running[id] = (progress, folder)
        reports[id] = ReportedDownload(id: id, path: url.path, total: progress.totalUnitCount, received: progress.completedUnitCount)
        return id
    }

    private func ended(_ id: UUID) {
        guard let download = running.removeValue(forKey: id) else { return }
        reports[id]?.end = download.progress.isCancelled ? .canceled : .finished
    }
}
