import Darwin
import Foundation

/// Watches Synology's daemon log for repeated read-only Git failures and performs a narrow,
/// reversible permission transaction. It never writes file contents and never touches the
/// File Provider `-2005` repair queue.
public actor GitSyncRecoveryService {
    public typealias SnapshotHandler = @Sendable (GitSyncRecoverySnapshot) async -> Void
    public typealias ActivityHandler = @Sendable (ActivityEvent) async -> Void

    private struct ActiveRepair {
        var recordID: UUID
        var path: String
        var root: String
        var download: GitSyncDownload
        var startedAt: Date
        var deadline: Date
    }

    private struct Retry {
        var download: GitSyncDownload
        var dates: [Date]
    }

    private let journal: GitSyncRecoveryJournal
    private let logTail: GitDaemonLogTail
    private let now: @Sendable () -> Date
    private let pollInterval: Duration
    private let completionTimeout: TimeInterval
    private let requiredFailures: Int
    private let failureWindow: TimeInterval
    private let calendar: Calendar

    private var settings: GitSyncRecoverySettings
    private var records: [GitSyncRecoveryRecord]
    private var journalUsable = true
    private var lastError: String?
    private var active: [String: ActiveRepair] = [:]
    private var sightings: [String: Retry] = [:]
    private var cooldowns: [String: Date] = [:]
    private var reported: [String: Date] = [:]
    private var workerDownloads: [String: GitSyncDownload] = [:]
    private var task: Task<Void, Never>?
    private var nextRestorationCheck: Date?
    private var starting = false
    private var isShuttingDown = false
    private var onSnapshot: SnapshotHandler?
    private var onActivity: ActivityHandler?

    public init(
        journal: GitSyncRecoveryJournal,
        logURL: URL = GitSyncRecoveryService.defaultLogURL,
        now: @escaping @Sendable () -> Date = { Date() },
        pollInterval: Duration = .seconds(2),
        completionTimeout: TimeInterval = 600,
        requiredFailures: Int = 2,
        failureWindow: TimeInterval = 60,
        calendar: Calendar = .current
    ) {
        self.journal = journal
        self.logTail = GitDaemonLogTail(url: logURL, start: .end)
        self.now = now
        self.pollInterval = max(pollInterval, .milliseconds(50))
        self.completionTimeout = max(1, completionTimeout)
        self.requiredFailures = max(1, requiredFailures)
        self.failureWindow = max(1, failureWindow)
        self.calendar = calendar
        settings = .disabled
        records = []
        do { records = try journal.loadRecords() }
        catch {
            journalUsable = false
            lastError = error.localizedDescription
        }
        // Interrupted permission changes must be restored even if settings cannot be read.
        do { settings = try journal.loadSettings() }
        catch { lastError = error.localizedDescription }
    }

    public static var defaultLogURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/SynologyDrive/log/daemon.log")
    }

    public func snapshot() -> GitSyncRecoverySnapshot {
        makeSnapshot()
    }

    public func setHandlers(onSnapshot: SnapshotHandler? = nil, onActivity: ActivityHandler? = nil) {
        self.onSnapshot = onSnapshot
        self.onActivity = onActivity
    }

    /// Starts the independent background loop. Launch-time recovery happens even when the
    /// feature is disabled, because a crash may have left a file writable.
    public func start() async {
        guard task == nil, !starting else { return }
        isShuttingDown = false
        starting = true
        defer { starting = false }
        await recoverInterruptedRecords()
        guard !isShuttingDown else { return }
        if settings.isEnabled { logTail.seekToRecent() }
        let interval = pollInterval
        task = Task { [weak self] in
            while !Task.isCancelled {
                await self?.tick()
                do { try await Task.sleep(for: interval) } catch { return }
            }
        }
        await emitSnapshot()
    }

    public func shutdown() async {
        isShuttingDown = true
        task?.cancel()
        task = nil
        await restoreAllActive(reason: "Unstuckerator is quitting.")
    }

    public func setEnabled(_ enabled: Bool) async throws {
        let wasEnabled = settings.isEnabled
        var updated = settings
        updated.isEnabled = enabled
        let save = Result { try saveSettings(updated) }
        // Revocation takes effect in memory even when its preference cannot be persisted.
        if enabled { try save.get() }
        settings = updated
        if enabled {
            if !wasEnabled { logTail.seekToRecent() }
            if task == nil { await start() }
        } else {
            sightings.removeAll()
            workerDownloads.removeAll()
            await restoreAllActive(reason: "Git recovery was turned off.")
            logTail.seekToEnd()
        }
        await emitSnapshot()
        try save.get()
    }

    public func addRoot(_ url: URL) async throws {
        _ = try await addFolders([url])
    }

    public func addFolders(_ urls: [URL], repositoriesOnly: Bool = false) async throws -> GitFolderAddition {
        // Process ancestors first so picking a parent and child together has the same result
        // in either Finder selection order. Commit the batch only after all paths validate.
        let paths = try Set(urls.map(Self.authorizedRoot)).sorted()
        var result = GitFolderAddition()
        var updated = settings
        var repositories = Set(settings.repositories)
        for path in paths {
            if let parent = updated.coveringFolder(for: path) {
                result.covered[path] = parent
                continue
            }
            if repositoriesOnly {
                guard repositories.insert(path).inserted else {
                    result.covered[path] = path
                    continue
                }
                try GitRepositoryDiscovery.validateRepository(URL(fileURLWithPath: path, isDirectory: true))
            } else {
                updated.roots.append(path)
            }
            result.added.append(path)
        }
        guard !result.added.isEmpty else { return result }
        updated.roots.sort()
        updated.repositories = repositories.sorted()
        let firstFolders = !settings.hasFolders
        try saveSettings(updated)
        settings = updated
        if settings.isEnabled && firstFolders { logTail.seekToRecent() }
        await emitSnapshot()
        return result
    }

    public func removeRoot(_ path: String) async throws {
        try await removeFolder(path, repositoriesOnly: false)
    }

    public func removeRepository(_ path: String) async throws {
        try await removeFolder(path, repositoriesOnly: true)
    }

    private func removeFolder(_ path: String, repositoriesOnly: Bool) async throws {
        var updated = settings
        if repositoriesOnly { updated.repositories.removeAll { $0 == path } }
        else { updated.roots.removeAll { $0 == path } }
        let save = Result { try saveSettings(updated) }
        settings = updated
        sightings = sightings.filter { root(for: $0.key) != nil }
        for repair in Array(active.values) where repair.root == path {
            await finish(path: repair.path, succeeded: false,
                         message: "The Git folder was removed from Git recovery.")
        }
        await emitSnapshot()
        try save.get()
    }

    // MARK: - Detection and execution

    private func tick() async {
        guard !isShuttingDown else { return }
        if let due = nextRestorationCheck, now() >= due {
            nextRestorationCheck = nil
            await recoverInterruptedRecords(offlineOnly: true)
        }
        guard !isShuttingDown else { return }
        // A storage error blocks new grants. Existing grants still need their completion or timeout.
        if active.isEmpty && (!journalUsable || !settings.isEnabled || !settings.hasFolders) { return }
        let cutoff = now().addingTimeInterval(-failureWindow)
        for line in logTail.readNewLines() {
            guard let event = GitSyncLogParser.observation(line, calendar: calendar) else { continue }
            switch event {
            case .pulled(let download, let worker):
                workerDownloads[worker] = download
            case .downloadPath(let download, let worker):
                // The ACL log repeats the session and path, but omits the event ID from PullEvent.
                if workerDownloads[worker]?.sameFile(as: download) != true {
                    workerDownloads[worker] = GitSyncFile.kind(for: download.path) == nil ? nil : download
                }
            case .permissionFailure(let path, let worker, let timestamp):
                guard let download = workerDownloads.removeValue(forKey: worker),
                      timestamp >= cutoff, timestamp <= now(),
                      download.path.hasPrefix("/"), path.hasSuffix(download.path),
                      GitSyncFile.kind(for: path) != nil, root(for: path) != nil,
                      active[path] == nil else { continue }
                var retry = sightings[path] ?? Retry(download: download, dates: [])
                if retry.download != download { retry = Retry(download: download, dates: []) }
                retry.dates = Array((retry.dates + [timestamp]).suffix(requiredFailures))
                sightings[path] = retry
            case .completed(let download, let worker, let timestamp):
                workerDownloads[worker] = nil
                await acknowledge(download, timestamp: timestamp)
            case .successful(let worker, let timestamp):
                // Clients that emit event IDs must complete that specific server event.
                if let download = workerDownloads.removeValue(forKey: worker), download.eventID == nil {
                    await acknowledge(download, timestamp: timestamp)
                }
            }
        }
        for repair in Array(active.values) where repair.deadline <= now() {
            await finish(path: repair.path, succeeded: false, message: nil)
        }
        sightings = sightings.compactMapValues { retry in
            let dates = retry.dates.filter { $0 >= cutoff }
            return dates.isEmpty ? nil : Retry(download: retry.download, dates: dates)
        }
        cooldowns = cooldowns.filter { $0.value > now() }
        reported = reported.filter { now().timeIntervalSince($0.value) <= 3600 }
        if active.isEmpty, let candidate = sightings.first(where: {
            $0.value.dates.count >= requiredFailures && cooldowns[$0.key] == nil
        }) {
            await beginRepair(path: candidate.key, download: candidate.value.download)
        }
    }

    private func acknowledge(_ download: GitSyncDownload, timestamp: Date) async {
        // A log batch can contain both old failures and their resolution before the app grants access.
        sightings = sightings.filter { _, retry in
            !download.acknowledges(retry.download) || timestamp < (retry.dates.last ?? .distantFuture)
        }
        if let repair = active.values.first(where: {
            download.acknowledges($0.download) && timestamp <= $0.deadline &&
                timestamp.timeIntervalSince1970 >= floor($0.startedAt.timeIntervalSince1970)
        }) {
            await finish(path: repair.path, succeeded: true,
                         message: "Synology completed the download and the original permissions were restored.")
        }
    }

    private func beginRepair(path: String, download: GitSyncDownload) async {
        guard !isShuttingDown, journalUsable, settings.isEnabled, let root = root(for: path) else { return }
        sightings[path] = nil
        var pending: GitSyncRecoveryRecord?
        do {
            let verified = try GitSyncFile.verifyAndAddOwnerWrite(path: path, root: root) { verified in
                let record = GitSyncRecoveryRecord(
                    path: verified.path,
                    root: root,
                    originalMode: verified.originalMode,
                    temporaryMode: verified.temporaryMode,
                    inode: verified.inode,
                    device: verified.device,
                    startedAt: now(),
                    state: .pending
                )
                try persist(record)
                pending = record
            }
            guard var record = pending else {
                throw GitSyncRecoveryError.journalUnavailable("The permission-change record was not created.")
            }
            record.state = .awaitingSynology
            do {
                try persist(record)
            } catch {
                // The durable record says the change was intended. If the follow-up state cannot
                // be saved, put the file back rather than leave an untracked writable file.
                try? GitSyncFile.restore(path: verified.path, root: root,
                                         originalMode: verified.originalMode, temporaryMode: verified.temporaryMode,
                                         inode: verified.inode, device: verified.device, confirmedDownload: false)
                throw error
            }
            let started = now()
            active[verified.path] = ActiveRepair(recordID: record.id, path: verified.path, root: root,
                                                 download: download, startedAt: started, deadline: started.addingTimeInterval(completionTimeout))
            cooldowns[verified.path] = started.addingTimeInterval(60)
            lastError = nil
            if !settings.isEnabled || settings.root(forGitFile: verified.path) == nil {
                await finish(path: verified.path, succeeded: false,
                             message: "Git recovery scope changed. The original permissions were restored.")
            } else {
                await emitSnapshot()
            }
        } catch {
            if var record = pending {
                record.state = .failed
                record.completedAt = now()
                record.message = error.localizedDescription
                try? persist(record)
                await emitActivity(for: record, succeeded: false)
            }
            lastError = error.localizedDescription
            if shouldReport(path: path) {
                if pending == nil {
                    let record = failedRecord(path: path, root: root, reason: error.localizedDescription)
                    try? persist(record)
                    await emitActivity(for: record, succeeded: false)
                }
            }
            await emitSnapshot()
            cooldowns[path] = now().addingTimeInterval(300)
        }
    }

    private func finish(path: String, succeeded: Bool, message: String?) async {
        guard let repair = active.removeValue(forKey: path),
              var record = records.first(where: { $0.id == repair.recordID }) else {
            return
        }
        var restored = false
        var restoreError: String?
        do {
            try GitSyncFile.restore(path: repair.path, root: repair.root,
                                    originalMode: record.originalMode, temporaryMode: record.temporaryMode,
                                    inode: record.inode, device: record.device, confirmedDownload: succeeded)
            restored = true
        } catch {
            restoreError = error.localizedDescription
        }
        record.completedAt = now()
        if restored {
            record.state = succeeded ? .restored : .failed
            record.message = message ?? (succeeded
                ? "The original permissions were restored."
                : "Synology did not confirm completion before the timeout; the original permissions were restored.")
        } else if !deferRestorationWhenOffline(&record) {
            record.state = .failed
            record.message = "Git permission recovery could not be verified: \(restoreError ?? "unknown error")"
        }
        try? persist(record)
        if restored && succeeded {
            lastError = nil
        } else {
            lastError = record.message
        }
        cooldowns[path] = now().addingTimeInterval(restored ? 60 : 300)
        await emitActivity(for: record, succeeded: restored && succeeded)
        await emitSnapshot()
    }

    private func restoreAllActive(reason: String) async {
        for repair in active.values.sorted(by: { $0.path < $1.path }) {
            await finish(path: repair.path, succeeded: false, message: reason + " The original permissions were restored.")
        }
    }

    private func deferRestorationWhenOffline(_ record: inout GitSyncRecoveryRecord) -> Bool {
        guard !FileManager.default.fileExists(atPath: record.root) else { return false }
        record.state = .restorationPending
        record.completedAt = nil
        record.message = "Waiting for the Git folder to become available to restore permissions."
        nextRestorationCheck = now().addingTimeInterval(60)
        return true
    }

    private func recoverInterruptedRecords(offlineOnly: Bool = false) async {
        guard journalUsable else { return }
        for var record in Array(records) where record.state.requiresRestoration {
            if offlineOnly && record.state != .restorationPending { continue }
            if record.state == .restorationPending && deferRestorationWhenOffline(&record) { continue }
            do {
                try GitSyncFile.restore(path: record.path, root: record.root,
                                        originalMode: record.originalMode, temporaryMode: record.temporaryMode,
                                        inode: record.inode, device: record.device, confirmedDownload: false)
                // Restoration after an interruption cannot establish that Synology finished.
                record.state = .failed
                record.completedAt = now()
                record.message = "The app restored the original permissions after an interruption. Download completion is unconfirmed."
            } catch {
                if !deferRestorationWhenOffline(&record) {
                    record.state = .failed
                    record.completedAt = now()
                    record.message = "An interrupted permission change could not be restored: \(error.localizedDescription)"
                }
            }
            lastError = record.message
            try? persist(record)
            await emitActivity(for: record, succeeded: false)
            await emitSnapshot()
        }
    }

    // MARK: - Matching, persistence, and reporting

    private func root(for path: String) -> String? {
        let path = URL(fileURLWithPath: path).standardizedFileURL.path
        return settings.root(forGitFile: path)
    }

    private func shouldReport(path: String) -> Bool {
        let key = path
        if let last = reported[key], now().timeIntervalSince(last) < 3600 { return false }
        reported[key] = now()
        return true
    }

    private func failedRecord(path: String, root: String, reason: String) -> GitSyncRecoveryRecord {
        GitSyncRecoveryRecord(path: path, root: root, originalMode: 0, temporaryMode: 0,
                              inode: 0, device: 0, startedAt: now(), completedAt: now(),
                              state: .failed, message: reason)
    }

    private func persist(_ record: GitSyncRecoveryRecord) throws {
        guard journalUsable else { throw GitSyncRecoveryError.journalUnavailable(lastError ?? "The journal is unavailable.") }
        var updated = records.filter { $0.id != record.id }
        updated.append(record)
        let activeRecords = updated.filter { $0.state.requiresRestoration }
        let finished = updated.filter { !$0.state.requiresRestoration }
            .sorted { $0.startedAt > $1.startedAt }
        updated = activeRecords + Array(finished.prefix(200))
        do {
            try journal.saveRecords(updated)
            records = updated
        } catch {
            journalUsable = false
            lastError = error.localizedDescription
            throw GitSyncRecoveryError.journalUnavailable(error.localizedDescription)
        }
    }

    private func saveSettings(_ settings: GitSyncRecoverySettings) throws {
        guard journalUsable else { throw GitSyncRecoveryError.journalUnavailable(lastError ?? "The journal is unavailable.") }
        do { try journal.saveSettings(settings) }
        catch {
            lastError = error.localizedDescription
            throw error
        }
    }

    private func emitActivity(for record: GitSyncRecoveryRecord, succeeded: Bool) async {
        let name = URL(fileURLWithPath: record.path).lastPathComponent
        let summary = succeeded
            ? "Git sync repaired \(name) and restored its original permissions."
            : "Git sync needs attention for \(name)."
        let event = ActivityEvent(
            id: UUID(),
            timestamp: now(),
            kind: succeeded ? .recovery : .compatibility,
            findingID: nil,
            summary: summary,
            details: record.message.map { "\(record.path): \($0)" } ?? record.path,
            result: record.state.rawValue
        )
        await onActivity?(event)
    }

    private func makeSnapshot() -> GitSyncRecoverySnapshot {
        let sorted = records.sorted { $0.startedAt > $1.startedAt }
        return GitSyncRecoverySnapshot(
            settings: settings,
            records: Array(sorted.prefix(100)),
            activePaths: active.values.map(\.path).sorted(),
            isWatching: task != nil && journalUsable && settings.isEnabled && settings.hasFolders,
            lastError: lastError
        )
    }

    private func emitSnapshot() async {
        await onSnapshot?(makeSnapshot())
    }

    // MARK: - Test hooks

    func tickForTesting() async { await tick() }
    func recoverForTesting() async { await recoverInterruptedRecords() }

    static func authorizedRoot(_ url: URL) throws -> String {
        guard url.isFileURL else { throw GitSyncRecoveryError.unsafePath(url.path) }
        let original = url.standardizedFileURL
        var info = stat()
        guard lstat(original.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
            throw GitSyncRecoveryError.unsafePath(original.path)
        }
        let resolved = original.resolvingSymlinksInPath()
        guard original.path == resolved.path, resolved.path != "/" else {
            throw GitSyncRecoveryError.unsafePath(original.path)
        }
        return resolved.path
    }
}
