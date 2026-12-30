import Foundation
import Synchronization

/// Everything a restore asks of macOS, so tests can stand in for it.
public struct EmptiedFileSystem: Sendable {
    /// Read-only status from macOS's File Provider.
    public var evaluate: @Sendable (_ path: String) async throws -> EvaluationParseResult
    public var isOpenForWriting: @Sendable (_ path: String) async throws -> Bool
    public var isOnlineOnly: @Sendable (URL) -> Bool
    /// Asks macOS to remove a file's contents from this Mac, as Finder's Remove Download does.
    public var clear: @Sendable (URL) throws -> Void
    public var download: @Sendable (URL) throws -> Void
    public var freeSpace: @Sendable (URL) throws -> Int64
    /// Where a shared folder is mounted, without contacting the server.
    public var mountedFolders: @Sendable (_ share: String) -> [String]
    public var pause: @Sendable (Duration) async throws -> Void
    public var now: @Sendable () -> Date
    /// Time that only passes while the Mac is awake. Only the difference between two values means something.
    public var uptime: @Sendable () -> Duration

    public init(
        evaluate: @escaping @Sendable (String) async throws -> EvaluationParseResult,
        isOpenForWriting: @escaping @Sendable (String) async throws -> Bool,
        isOnlineOnly: @escaping @Sendable (URL) -> Bool,
        clear: @escaping @Sendable (URL) throws -> Void,
        download: @escaping @Sendable (URL) throws -> Void,
        freeSpace: @escaping @Sendable (URL) throws -> Int64,
        mountedFolders: @escaping @Sendable (String) -> [String],
        pause: @escaping @Sendable (Duration) async throws -> Void,
        now: @escaping @Sendable () -> Date,
        uptime: @escaping @Sendable () -> Duration
    ) {
        self.evaluate = evaluate
        self.isOpenForWriting = isOpenForWriting
        self.isOnlineOnly = isOnlineOnly
        self.clear = clear
        self.download = download
        self.freeSpace = freeSpace
        self.mountedFolders = mountedFolders
        self.pause = pause
        self.now = now
        self.uptime = uptime
    }

    public static func live() -> EmptiedFileSystem {
        let runner = ProcessCommandRunner()
        return EmptiedFileSystem(
            evaluate: { path in
                let result = try await runner.run(executable: URL(fileURLWithPath: "/usr/bin/fileproviderctl"), arguments: ["evaluate", path])
                guard result.exitCode == 0 else { throw MonitoringError.blocked(reason: "The provider check did not complete successfully.") }
                return FileProviderParser.parse(result.standardOutput)
            },
            isOpenForWriting: { try await SystemOpenWriteProbe().isOpenForWriting(path: $0) },
            isOnlineOnly: { LocalFileState($0.path)?.isOnlineOnly ?? false },
            clear: { try FileManager.default.evictUbiquitousItem(at: $0) },
            download: { try FileManager.default.startDownloadingUbiquitousItem(at: $0) },
            freeSpace: { folder in
                // A new URL each time: a URL keeps the values it has already read.
                try URL(fileURLWithPath: folder.path).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
                    .volumeAvailableCapacityForImportantUsage ?? 0
            },
            mountedFolders: { MountedShares.folders(named: $0) },
            pause: { try await Task.sleep(for: $0) },
            now: { Date() },
            uptime: { [start = SuspendingClock.now] in start.duration(to: .now) })
    }
}

/// Runs file work that can block for long, such as reading from a server, off Swift's shared threads.
func offloaded<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global(qos: .utility).async { continuation.resume(with: Result { try autoreleasepool(invoking: work) }) }
    }
}

/// Waits for an answer where nothing can suspend, such as under file coordination. Only inside `offloaded`: Swift's shared threads mustn't block.
func awaited<T: Sendable>(_ question: @escaping @Sendable () async throws -> T) throws -> T {
    let answer = Mutex<Result<T, any Error>>(.failure(CancellationError())), isAnswered = DispatchSemaphore(value: 0)
    Task.detached(priority: .utility) {
        let result: Result<T, any Error>
        do { result = .success(try await question()) } catch { result = .failure(error) }
        answer.withLock { $0 = result }
        isAnswered.signal()
    }
    isAnswered.wait()
    return try answer.withLock { $0 }.get()
}
