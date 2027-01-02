import Foundation

/// Everything `InterruptedDownloadService` asks of macOS and Synology Drive, so tests can stand in for it.
struct DownloadSystem: Sendable {
    /// What Synology Drive is downloading, as far as its open files tell.
    var transfers: @Sendable () -> [SynologyTransfer]
    /// Listens for macOS's reports at these folders and no others.
    var listen: @Sendable (_ folders: Set<String>) async -> Void
    /// Every download macOS reports there, and once each that ended since the last call.
    var reports: @Sendable () async -> [ReportedDownload]
    var stop: @Sendable (ReportedDownload.ID) async -> Void
    /// Asks macOS to download a file, as Finder's Download Now does.
    var request: @Sendable (_ path: String) async throws -> Void
    /// Whether macOS still means to download a file somebody asked for.
    var isRequested: @Sendable (_ path: String) async -> Bool
    /// Whether none of Synology Drive's background tasks began or ended within the last half minute.
    var isQuiet: @Sendable () async -> Bool
    var state: @Sendable (_ path: String) -> LocalFileState?
    /// The folders in a watched one that directly contain online-only files of at least this size.
    var folders: @Sendable (_ watched: String, _ size: Int64) throws -> Set<String>
    var pause: @Sendable (Duration) async throws -> Void
    var now: @Sendable () -> Date
    /// Time that only passes while the Mac is awake. Only the difference between two values means something.
    var uptime: @Sendable () -> Duration

    static func live() -> DownloadSystem {
        let probe = SynologyTransferProbe(), reports = DownloadReports()
        return DownloadSystem(
            transfers: { probe.transfers() },
            listen: { await reports.listen(at: $0) },
            reports: { await reports.current() },
            stop: { await reports.stop($0) },
            // macOS can take seconds to answer these two while it puts another large file in its place.
            request: { path in try await offloaded { try FileManager.default.startDownloadingUbiquitousItem(at: URL(fileURLWithPath: path)) } },
            isRequested: { path in
                let isRequested = try? await offloaded {
                    // A new URL each time: a URL keeps the values it has already read.
                    try URL(fileURLWithPath: path).resourceValues(forKeys: [.ubiquitousItemDownloadRequestedKey]).ubiquitousItemDownloadRequested
                }
                return isRequested.flatMap(\.self) ?? false
            },
            isQuiet: { await SynologyBackgroundTasks.areQuiet() },
            state: { LocalFileState($0) },
            folders: { try OnlineOnlySearch.folders(in: $0, withFilesOf: $1) },
            pause: { try await Task.sleep(for: $0) },
            now: { Date() },
            uptime: { [start = SuspendingClock.now] in start.duration(to: .now) })
    }
}

/// The background tasks of Synology Drive's File Provider. It logs when one begins or ends.
enum SynologyBackgroundTasks {
    static func areQuiet() async -> Bool {
        let predicate = #"process == "SynologyDriveFileProvider" AND (eventMessage CONTAINS "Init FileProviderExtension" OR eventMessage CONTAINS "invalidate()")"#
        let result = try? await BoundedProcess.run(executable: URL(fileURLWithPath: "/usr/bin/log"),
            arguments: ["show", "--last", "35s", "--style", "compact", "--info", "--debug", "--predicate", predicate], timeout: 20, outputLimit: 65_536)
        return interpret(result)
    }

    /// Only an administrator may read the log. Without an answer the next download just starts, and is stopped again if it's lost.
    static func interpret(_ result: CommandResult?) -> Bool {
        guard let result, result.exitCode == 0 else { return true }
        return !result.standardOutput.contains("FileProviderExtension")
    }
}
