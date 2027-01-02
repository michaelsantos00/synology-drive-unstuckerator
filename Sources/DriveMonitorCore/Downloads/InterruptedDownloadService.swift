import Foundation

/// Files that are being downloaded again.
public struct InterruptedDownloadsSnapshot: Equatable, Sendable {
    public struct File: Equatable, Sendable, Identifiable {
        public var path: String
        /// False while the next try waits for a quiet moment.
        public var isDownloading: Bool

        public var id: String { path }
        public var filename: String { URL(fileURLWithPath: path).lastPathComponent }

        public init(path: String, isDownloading: Bool) {
            self.path = path
            self.isDownloading = isDownloading
        }
    }

    public var files: [File]

    public init(files: [File] = []) { self.files = files }
}

/// Downloads a file again when Synology Drive deletes the download while it's still running.
///
/// Synology Drive's File Provider empties its folder for temporary files whenever one of its background tasks ends, and again half
/// a minute after that task began. Downloads that are running then lose their files, also those in other synced folders. They go
/// on to the last byte and only fail there: the file is online-only again, and nothing shows an error. This notices the loss
/// within seconds, stops the download, and asks macOS for the file again at a quiet moment.
public actor InterruptedDownloadService {
    public typealias SnapshotHandler = @Sendable (InterruptedDownloadsSnapshot) async -> Void
    public typealias ActivityHandler = @Sendable (ActivityEvent) async -> Void

    /// Smaller files are here within seconds.
    static let leastSize: Int64 = 50_000_000
    /// How many downloads of a file may fail before this gives up.
    static let tries = 10
    private static let idleInterval = Duration.seconds(3)
    private static let activeInterval = Duration.seconds(1)
    /// How long macOS gets to move a finished download to its place, or to start one.
    private static let patience = Duration.seconds(20)

    private struct Download {
        var report: ReportedDownload
        /// The file Synology Drive is writing it to.
        var file: UInt64?
        /// How many looks in a row found that file deleted.
        var looksDeleted = 0
        var endedAt: Duration?
    }

    private struct Rescue {
        enum Phase { case waiting(since: Duration), requested(at: Duration) }

        var inode: UInt64
        var failures = 0
        var phase: Phase
    }

    private let catalog: SynologyCatalog
    private let system: DownloadSystem
    /// The folders to look after. Nil while this is turned off or monitoring is paused.
    private let watchedFolders: @Sendable () async -> [String]?

    private var downloads: [ReportedDownload.ID: Download] = [:]
    private var rescues: [String: Rescue] = [:]
    /// Downloads this stopped, until macOS reports their end.
    private var stopped: [ReportedDownload.ID: (path: String, at: Duration)] = [:]
    /// The files Synology Drive was writing at the last look, and those a search was already made for.
    private var lastSeen: Set<UInt64> = [], searchedFor: Set<UInt64> = []
    private var nextSearch = Duration.zero, nextQuietCheck = Duration.zero, lastActive = Duration.zero
    private var isListening = false
    private var reported = InterruptedDownloadsSnapshot()
    private var loop: Task<Void, Never>?
    private var onSnapshot: SnapshotHandler?
    private var onActivity: ActivityHandler?

    public init(catalog: SynologyCatalog, watchedFolders: @escaping @Sendable () async -> [String]?) {
        self.init(catalog: catalog, system: .live(), watchedFolders: watchedFolders)
    }

    init(catalog: SynologyCatalog, system: DownloadSystem, watchedFolders: @escaping @Sendable () async -> [String]?) {
        self.catalog = catalog
        self.system = system
        self.watchedFolders = watchedFolders
    }

    public func setHandlers(onSnapshot: SnapshotHandler? = nil, onActivity: ActivityHandler? = nil) {
        self.onSnapshot = onSnapshot
        self.onActivity = onActivity
    }

    public func start() {
        guard loop == nil else { return }
        loop = Task { [weak self, system] in
            while !Task.isCancelled {
                guard let pause = await self?.look() else { return }
                do { try await system.pause(pause) } catch { return }
            }
        }
    }

    public func shutdown() {
        loop?.cancel()
        loop = nil
    }

    /// Forgets the files that were to be downloaded again, and stops those that are being downloaded.
    public func stopRetrying() async {
        let running = downloads.values.filter { $0.endedAt == nil && rescues[$0.report.path] != nil }
        rescues = [:]
        for download in running { await stop(download.report) }
        await emitSnapshot()
    }

    // MARK: - Looking

    /// Looks once at what Synology Drive is downloading, and returns how long to wait before the next look.
    @discardableResult
    func look() async -> Duration {
        let transfers = system.transfers()
        stopped = stopped.filter { system.uptime() - $0.value.at < Self.patience }
        guard !transfers.isEmpty || !downloads.isEmpty || !rescues.isEmpty || !stopped.isEmpty else {
            lastSeen = []
            // Downloads often come one after the other, so this keeps listening for a while.
            if isListening, system.uptime() - lastActive > .seconds(60) { await listen(at: []) }
            return Self.idleInterval
        }
        lastActive = system.uptime()
        guard let watched = await watchedFolders() else {
            await reset()
            return Self.idleInterval
        }
        let reports = await system.reports(), ids = Set(reports.map(\.id))
        downloads = downloads.filter { $0.value.endedAt != nil || ids.contains($0.key) }
        rescues = rescues.filter { Self.isWatched($0.key, in: watched) }
        for report in reports { update(report, in: watched) }
        match(transfers)
        await judge(transfers)
        await goOn()
        await emitSnapshot()
        await search(for: transfers, in: watched)
        let isIdle = downloads.isEmpty && rescues.isEmpty && (transfers.isEmpty || !isListening)
        return isIdle ? Self.idleInterval : Self.activeInterval
    }

    private func reset() async {
        (downloads, rescues, stopped, lastSeen, searchedFor) = ([:], [:], [:], [], [])
        if isListening { await listen(at: []) }
        await emitSnapshot()
    }

    private func listen(at folders: Set<String>) async {
        isListening = !folders.isEmpty
        await system.listen(folders)
    }

    /// Starts listening where large files can be downloaded, once Synology Drive downloads something this doesn't know.
    private func search(for transfers: [SynologyTransfer], in watched: [String]) async {
        let files = Set(transfers.map(\.file)), known = Set(downloads.values.compactMap(\.file))
        // Most downloads are small and already over at the next look.
        let new = files.intersection(lastSeen).subtracting(known).subtracting(searchedFor)
        lastSeen = files
        searchedFor.formIntersection(files)
        guard !new.isEmpty, system.uptime() >= nextSearch else { return }
        let busy = Set(transfers.filter { new.contains($0.file) }.flatMap(\.taskIDs))
        let catalog = catalog, system = system, started = system.uptime()
        let folders = try? await offloaded { () -> Set<String> in
            let tasks = try catalog.tasks().filter(\.isOnDemand)
            let places = watched.compactMap { folder in tasks.first { $0.contains(folder) }.map { (folder: folder, task: $0.id) } }
            guard places.contains(where: { busy.contains($0.task) }) else { return [] }
            return places.reduce(into: []) { found, place in found.formUnion((try? system.folders(place.folder, Self.leastSize)) ?? []) }
        }
        let took = system.uptime() - started
        guard let folders else {
            // Synology Drive was busy updating its records.
            nextSearch = system.uptime() + .seconds(10)
            return
        }
        searchedFor.formUnion(new)
        guard !folders.isEmpty else { return }
        await listen(at: folders)
        // This takes a while in a very large folder, so never for more than about 2% of the time.
        nextSearch = system.uptime() + max(.seconds(60), took * 50)
    }

    // MARK: - Running downloads

    private static func isWatched(_ path: String, in folders: [String]) -> Bool { folders.contains { path.hasPrefix($0 + "/") } }

    private func update(_ report: ReportedDownload, in watched: [String]) {
        if stopped[report.id] != nil {
            if report.end != nil { stopped[report.id] = nil }
            return
        }
        // A restore downloads its own copy to check it, and asks for it again itself.
        guard report.total >= Self.leastSize, !report.path.contains(".__requeued-"), Self.isWatched(report.path, in: watched) else { return }
        guard report.end != .canceled else {
            // Whoever stopped it doesn't want the file now.
            downloads[report.id] = nil
            rescues[report.path] = nil
            return
        }
        var download = downloads[report.id] ?? Download(report: report)
        download.report = report
        if report.end != nil { download.endedAt = system.uptime() }
        downloads[report.id] = download
        rescues[report.path]?.phase = .requested(at: system.uptime())
    }

    /// Finds the file each download is written to. macOS reports what has arrived a moment after Synology Drive wrote it.
    private func match(_ transfers: [SynologyTransfer]) {
        var free = transfers.filter { transfer in !downloads.values.contains { $0.file == transfer.file } }
        for (id, download) in downloads where download.file == nil && download.endedAt == nil && download.report.received > 0 {
            let near = free.filter { Self.isClose($0, to: download.report) }
                .map { (transfer: $0, distance: abs($0.size - download.report.received)) }.sorted { $0.distance < $1.distance }
            guard let nearest = near.first else { continue }
            // Two downloads can be equally far along. That only matters when just one of them is lost, and it changes.
            if near.count > 1, near[1].distance < nearest.distance * 3 + 1_000_000, near[1].transfer.isDeleted != nearest.transfer.isDeleted { continue }
            downloads[id]?.file = nearest.transfer.file
            free.removeAll { $0.file == nearest.transfer.file }
        }
    }

    private static func isClose(_ transfer: SynologyTransfer, to report: ReportedDownload) -> Bool {
        abs(transfer.size - report.received) <= max(8_000_000, report.received / 10)
    }

    private func judge(_ transfers: [SynologyTransfer]) async {
        // Meanwhile someone may call it off, so each one is looked up when it's its turn.
        for id in Array(downloads.keys) {
            guard let download = downloads[id] else { continue }
            let path = download.report.path
            if let endedAt = download.endedAt {
                if system.state(path)?.isOnlineOnly != true {
                    downloads[id] = nil
                } else if system.uptime() - endedAt >= Self.patience {
                    downloads[id] = nil
                    // It can lose its file in the last second as well. One that broke off earlier had another reason.
                    let isLost = download.looksDeleted > 0 || download.report.received >= download.report.total / 10 * 9
                    if isLost || rescues[path] != nil { await fail(path) }
                }
            } else if let transfer = transfers.first(where: { $0.file == download.file }) {
                // They grow together for as long as they belong together.
                let isSame = Self.isClose(transfer, to: download.report)
                if !isSame { downloads[id]?.file = nil }
                let looks = isSame && transfer.isDeleted ? download.looksDeleted + 1 : 0
                downloads[id]?.looksDeleted = looks
                guard looks >= 2 else { continue }
                await fail(path)
                await stop(download.report)
            }
        }
    }

    private func stop(_ report: ReportedDownload) async {
        downloads[report.id] = nil
        stopped[report.id] = (report.path, system.uptime())
        await system.stop(report.id)
    }

    // MARK: - Downloading again

    /// How long to wait after a failed download. Whatever Synology Drive still has to clean up is done within 30 seconds, and the
    /// NAS turns down a file that is asked for again too soon.
    private static func wait(after failures: Int) -> Duration { .seconds([40, 60, 120, 300][min(failures, 4) - 1]) }

    private func fail(_ path: String) async {
        guard let state = system.state(path), state.isOnlineOnly else { return }
        let waiting = Rescue.Phase.waiting(since: system.uptime())
        var rescue = rescues[path] ?? Rescue(inode: state.inode, phase: waiting)
        rescue.failures += 1
        rescue.phase = waiting
        rescues[path] = rescue.failures < Self.tries ? rescue : nil
        let name = URL(fileURLWithPath: path).lastPathComponent
        if rescue.failures == 1 {
            await emit(.requeueStarted, "Synology Drive deleted the download of “\(name)” while it was running.",
                       details: "\(path)\nIt’s downloaded again at a quiet moment.")
        } else if rescues[path] == nil {
            await emit(.requeueFailed, "“\(name)” couldn’t be downloaded.",
                       details: "\(path)\nSynology Drive deleted the download while it was running, and \(Self.tries - 1) more tries didn’t work either. The file on the NAS is fine. Try again when Synology Drive is less busy.")
        }
    }

    private func goOn() async {
        var isQuiet: Bool?
        for path in Array(rescues.keys) {
            guard let rescue = rescues[path] else { continue }
            // It was deleted, moved, or replaced meanwhile.
            guard let state = system.state(path), state.inode == rescue.inode else { rescues[path] = nil; continue }
            guard state.isOnlineOnly else {
                rescues[path] = nil
                await emit(.recovery, "Downloaded “\(URL(fileURLWithPath: path).lastPathComponent)”.",
                           details: "\(path)\nSynology Drive had deleted the download while it was running. Try \(rescue.failures + 1) worked.")
                continue
            }
            switch rescue.phase {
            case .requested(let time):
                guard system.uptime() - time >= Self.patience else { continue }
                // macOS runs three downloads at a time and reports the others only when it's their turn.
                let isQueued = await system.isRequested(path)
                // It may have been called off meanwhile.
                guard rescues[path] != nil else { continue }
                if isQueued { rescues[path]?.phase = .requested(at: system.uptime()) } else { await fail(path) }
            case .waiting(let since):
                // The old download has to be gone, or macOS takes the request for that one.
                guard !stopped.values.contains(where: { $0.path == path }) else { continue }
                let overdue = system.uptime() - since - Self.wait(after: rescue.failures)
                guard overdue >= .zero else { continue }
                if isQuiet == nil { isQuiet = await checkQuiet() }
                // Synology Drive can be busy for hours. And this may have been called off during the check.
                guard isQuiet == true || overdue >= .seconds(600), rescues[path] != nil else { continue }
                rescues[path]?.phase = .requested(at: system.uptime())
                do { try await system.request(path) } catch { if rescues[path] != nil { await fail(path) } }
            }
        }
    }

    /// Whether Synology Drive has nothing left to clean up. Asked every 10 seconds at most.
    private func checkQuiet() async -> Bool {
        guard system.uptime() >= nextQuietCheck else { return false }
        if await system.isQuiet() { return true }
        nextQuietCheck = system.uptime() + .seconds(10)
        return false
    }

    // MARK: - Telling

    private func emit(_ kind: ActivityKind, _ summary: String, details: String) async {
        await onActivity?(ActivityEvent(id: UUID(), timestamp: system.now(), kind: kind, summary: summary, details: details))
    }

    private func emitSnapshot() async {
        let files = rescues.map { path, rescue in
            if case .waiting = rescue.phase { InterruptedDownloadsSnapshot.File(path: path, isDownloading: false) }
            else { InterruptedDownloadsSnapshot.File(path: path, isDownloading: true) }
        }
        let snapshot = InterruptedDownloadsSnapshot(files: files.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending })
        guard snapshot != reported else { return }
        reported = snapshot
        await onSnapshot?(snapshot)
    }
}
