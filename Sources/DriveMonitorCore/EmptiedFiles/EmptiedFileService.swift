import Foundation

/// Finds files that are empty on this Mac but not on the NAS, and restores them when asked. It never starts a restore itself.
public actor EmptiedFileService {
    public typealias SnapshotHandler = @Sendable (EmptiedFilesSnapshot) async -> Void
    public typealias ActivityHandler = @Sendable (ActivityEvent) async -> Void

    /// How long a file has to stay empty before it's reported, so a change on its way through isn't.
    static let settlingTime: TimeInterval = 60

    private let store: EmptiedFileStore
    private let catalog: SynologyCatalog
    private let system: EmptiedFileSystem
    private let access: RepairAccess
    private let restorer: EmptiedFileRestorer
    /// The folders to look in. Nil while monitoring is paused.
    private let watchedFolders: @Sendable () async -> [String]?
    private let interval: Duration

    private var files: [String: EmptiedFile] = [:]
    private var sightings: [String: (file: EmptiedFile, since: Date)] = [:]
    private var problem: String?
    private var lastChecked: Date?
    private var nextSearch = Date.distantPast
    /// Watched folders the last search couldn't read.
    private var unsearched: [String] = []
    private var isChecking = false

    private var queue: [(file: EmptiedFile, source: URL?)] = []
    private var active: (file: EmptiedFile, task: Task<EmptiedFileRestorer.Outcome, Error>)?
    private var step: EmptiedFileStep?
    private var failures: [String: String] = [:]
    private var worker: Task<Void, Never>?

    private var loop: Task<Void, Never>?
    private var isShuttingDown = false
    private var onSnapshot: SnapshotHandler?
    private var onActivity: ActivityHandler?

    public init(store: EmptiedFileStore, access: RepairAccess, catalog: SynologyCatalog, system: EmptiedFileSystem = .live(),
                interval: Duration = .seconds(60), watchedFolders: @escaping @Sendable () async -> [String]?) {
        self.store = store
        self.access = access
        self.catalog = catalog
        self.system = system
        self.interval = interval
        self.watchedFolders = watchedFolders
        restorer = EmptiedFileRestorer(catalog: catalog, store: store, system: system)
    }

    public func setHandlers(onSnapshot: SnapshotHandler? = nil, onActivity: ActivityHandler? = nil) {
        self.onSnapshot = onSnapshot
        self.onActivity = onActivity
    }

    public func start() {
        guard loop == nil else { return }
        isShuttingDown = false
        store.removeLeftovers()
        let interval = interval
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.check()
                do { try await Task.sleep(for: interval) } catch { return }
            }
        }
    }

    public func shutdown() async {
        isShuttingDown = true
        loop?.cancel()
        loop = nil
        queue.removeAll()
        active?.task.cancel()
        // An unreachable server can hold a read for minutes. If this runs out, the next launch finishes the cleanup.
        for _ in 0..<50 where worker != nil { try? await Task.sleep(for: .milliseconds(100)) }
    }

    public func snapshot() -> EmptiedFilesSnapshot {
        let ignored = Set(store.state.ignored.map(\.version))
        let sorted = files.values.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        return EmptiedFilesSnapshot(files: sorted.filter { !ignored.contains($0.version) }, ignored: sorted.filter { ignored.contains($0.version) },
                                    activeID: active?.file.id, step: step, queued: queue.map(\.file.id), failures: failures,
                                    problem: problem, lastChecked: lastChecked)
    }

    // MARK: - Finding

    public func searchNow() async { await check(searching: true) }

    func check(searching: Bool = false) async {
        guard !isChecking, !isShuttingDown else {
            // The running check may not be a search, so the next one is.
            if searching { nextSearch = .distantPast }
            return
        }
        isChecking = true
        defer { isChecking = false }
        await settleUnfinished()
        guard let watched = await watchedFolders() else { return }
        do {
            let isSearch = searching || system.now() >= nextSearch
            let (found, unread) = try await matches(in: watched, searching: isSearch)
            problem = (unread + unsearched.filter(watched.contains)).first.map {
                "“\(URL(fileURLWithPath: $0).lastPathComponent)” can’t be read right now, so it isn’t checked for empty files."
            }
            await sort(found, unread: unread)
            if isSearch, unread.isEmpty { try forget(keeping: found) }
        } catch {
            problem = error.localizedDescription
        }
        await emitSnapshot()
    }

    /// A search reads every watched on-demand folder. Between searches only the files already found are looked at again.
    /// Also returns the folders it couldn't look into: nothing is known about them now.
    private func matches(in watched: [String], searching: Bool) async throws -> (found: [String: EmptiedFile], unread: [String]) {
        // A folder inside another watched one is covered by it.
        let folders = Set(watched).filter { folder in !watched.contains { folder.hasPrefix($0 + "/") } }.sorted()
        let known = files.values.map(\.path) + sightings.values.map(\.file.path)
        guard !folders.isEmpty, searching || !known.isEmpty else { return ([:], []) }
        let catalog = catalog, started = ContinuousClock.now
        let (found, unread) = try await offloaded {
            let tasks = try catalog.tasks().filter(\.isOnDemand)
            var found: [EmptiedFile] = [], unread: [String] = []
            for folder in folders {
                guard LocalFileState(folder) != nil else { unread.append(folder); continue }
                guard let task = tasks.first(where: { $0.contains(folder) }) else { continue }
                var paths = known.filter { $0.hasPrefix(folder + "/") }
                if searching {
                    do { paths = try EmptyFileSearch.files(in: folder) } catch { unread.append(folder); continue }
                }
                guard !paths.isEmpty else { continue }
                found += try catalog.withItems(of: task) { items in try paths.compactMap { try EmptiedFile.match(path: $0, task: task, items: items) } }
            }
            return (found, unread)
        }
        if searching {
            // Hourly, sooner after a folder couldn't be read, and never more than about 1% of the time for a very large folder.
            let seconds = Double((ContinuousClock.now - started).components.seconds)
            nextSearch = system.now().addingTimeInterval(max(unread.isEmpty ? 3600 : 300, seconds * 100))
            unsearched = unread
            if unread.isEmpty { lastChecked = system.now() }
        }
        return (Dictionary(found.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }), unread)
    }

    /// Keeps files that are still empty, and confirms new ones once they have been empty for a while.
    private func sort(_ found: [String: EmptiedFile], unread: [String]) async {
        for (id, file) in files where id != active?.file.id && !unread.contains(where: { file.path.hasPrefix($0 + "/") }) {
            files[id] = found[id].flatMap { $0.hash == file.hash ? $0 : nil }
        }
        sightings = sightings.filter { id, sighting in found[id].map { $0.version == sighting.file.version && $0.inode == sighting.file.inode } ?? false }
        failures = failures.filter { files[$0.key] != nil }
        var confirmed: [EmptiedFile] = []
        for (id, file) in found where files[id] == nil {
            guard let sighting = sightings[id] else {
                sightings[id] = (file, system.now())
                continue
            }
            guard system.now().timeIntervalSince(sighting.since) >= Self.settlingTime,
                  let status = try? await system.evaluate(file.path) else { continue }
            // Any other answer means the file is still changing. The next search starts over with it.
            sightings[id] = nil
            guard case .item(let item) = status, EvaluationClassification.classify(status) == .uploaded,
                  item.itemIdentifier == String(file.itemID) else { continue }
            files[id] = file
            confirmed.append(file)
        }
        let state = store.state, known = state.announced.union(state.ignored.map(\.version))
        let new = confirmed.filter { !known.contains($0.version) }.sorted { $0.path < $1.path }
        guard !new.isEmpty else { return }
        try? store.update { $0.announced.formUnion(new.map(\.version)) }
        await emit(.findingConfirmed, new.count == 1 ? "“\(new[0].filename)” is empty on this Mac, but not on the NAS."
                   : "\(new.count) files are empty on this Mac, but not on the NAS.",
                   details: new.prefix(20).map(\.path).joined(separator: "\n"))
    }

    /// A file that has contents again is new if macOS ever empties it once more.
    private func forget(keeping found: [String: EmptiedFile]) throws {
        let versions = Set(found.values.map(\.version))
        try store.update { state in
            state.announced.formIntersection(versions)
            state.ignored.removeAll { !versions.contains($0.version) }
        }
    }

    // MARK: - Choices

    public func setIgnored(_ isIgnored: Bool, ids: [String]) async throws {
        let chosen = ids.compactMap { files[$0] }
        try store.update { state in
            state.ignored.removeAll { file in chosen.contains { $0.version == file.version } }
            if isIgnored { state.ignored += chosen }
        }
        if isIgnored { await cancel(ids) }
        await emitSnapshot()
    }

    /// Restores files one at a time, in the order asked. `source` is a copy the user chose for a single file.
    public func restore(_ ids: [String], from source: URL? = nil) async {
        for id in ids where active?.file.id != id && !queue.contains(where: { $0.file.id == id }) {
            guard let file = files[id] else { continue }
            failures[id] = nil
            queue.append((file, source))
        }
        if worker == nil, !queue.isEmpty, !isShuttingDown { worker = Task { await self.work() } }
        await emitSnapshot()
    }

    /// Stops the restores of these files, or all of them.
    public func cancel(_ ids: [String]? = nil) async {
        queue.removeAll { ids?.contains($0.file.id) ?? true }
        if let active, ids?.contains(active.file.id) ?? true { active.task.cancel() }
        await emitSnapshot()
    }

    // MARK: - Restoring

    private func work() async {
        while !queue.isEmpty, !isShuttingDown {
            await settleUnfinished()
            guard !queue.isEmpty else { break }
            let (file, source) = queue.removeFirst()
            // It may have its contents again by now.
            guard files[file.id] != nil else { continue }
            let restorer = restorer, access = access
            let task = Task {
                try await access.withAccess(to: file.path) {
                    try await restorer.restore(file, from: source) { [weak self] step in await self?.report(step) }
                }
            }
            active = (file, task)
            await emitSnapshot()
            let result = await task.result
            active = nil
            step = nil
            switch result {
            case .success(let outcome):
                files[file.id] = nil
                await emit(.recovery, "Restored “\(file.filename)”.", details: Self.details(outcome, file))
            case .failure(is CancellationError): break
            case .failure(let error):
                failures[file.id] = error.localizedDescription
                await emit(.requeueFailed, "“\(file.filename)” couldn’t be restored.", details: "\(file.path)\n\(error.localizedDescription)")
            }
            await emitSnapshot()
        }
        worker = nil
    }

    private static func details(_ outcome: EmptiedFileRestorer.Outcome, _ file: EmptiedFile) -> String {
        let note = switch outcome {
        case .downloaded: "macOS downloaded its contents."
        case .replaced(isConfirmed: true): "A new copy with the same contents replaced the empty file."
        case .replaced(isConfirmed: false): "A new copy with the same contents replaced the empty file. macOS hasn’t passed its name on to Synology Drive yet."
        }
        return "\(file.path)\n\(note)"
    }

    /// Finishes or undoes the restore a crash or a missing folder interrupted.
    private func settleUnfinished() async {
        guard active == nil, let record = store.state.active else { return }
        let name = record.file.filename
        do {
            switch try restorer.settle(record) {
            case .finished: await emit(.recovery, "Finished restoring “\(name)” after an interruption.", details: record.file.path)
            case .undone: await emit(.requeueFailed, "An interrupted restore of “\(name)” was undone.", details: "\(record.file.path)\nThe file wasn’t changed.")
            case .waiting: break
            }
        } catch {
            // A record that is still there is tried again. Reporting it each time would fill the history.
            guard store.state.active == nil else { return }
            await emit(.requeueFailed, "An interrupted restore of “\(name)” needs a look.", details: "\(record.file.path)\n\(error.localizedDescription)")
        }
    }

    private func report(_ step: EmptiedFileStep) async {
        self.step = step
        await emitSnapshot()
    }

    private func emit(_ kind: ActivityKind, _ summary: String, details: String) async {
        await onActivity?(ActivityEvent(id: UUID(), timestamp: system.now(), kind: kind, summary: summary, details: details))
    }

    private func emitSnapshot() async { await onSnapshot?(snapshot()) }
}
