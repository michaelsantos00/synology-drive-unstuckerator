import Foundation

/// Finds files that are empty on this Mac but not on the NAS, and restores them when asked. It never starts a restore itself.
public actor EmptiedFileService {
    public typealias SnapshotHandler = @Sendable (EmptiedFilesSnapshot) async -> Void
    public typealias ActivityHandler = @Sendable (ActivityEvent) async -> Void
    public typealias HistoryHandler = @Sendable (ActivityEvent) async throws -> Void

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
    private var unfinished: String?
    private var lastChecked: Date?
    private var nextSearch = Date.distantPast
    /// Watched folders, or folders inside them, that the last search couldn't read.
    private var unsearched: Set<String> = []
    private var isChecking = false

    private var queue: [(file: EmptiedFile, source: URL?)] = []
    private var active: (file: EmptiedFile, task: Task<Void, Never>)?
    private var step: EmptiedFileStep?
    private var failures: [String: String] = [:]
    private var worker: Task<Void, Never>?
    private var isSettling = false

    /// What this launch knows about the restore on record.
    private struct Pending {
        /// Each of these goes into the history once, although cleaning up may take many tries.
        enum Fact: Hashable { case isBack, isUndone, isOpenElsewhere, isUnfinished, left(EmptiedFileNote) }

        var workFolder: String?
        /// How it ended. Nil when it was interrupted.
        var attempt: Result<EmptiedFileRestorer.Outcome, Error>?
        var told: Set<Fact> = []
    }
    private var pending = Pending()
    /// Events the history doesn't have yet. A restore stays on record until it has them.
    private var unsaved: [ActivityEvent] = []

    private var loop: Task<Void, Never>?
    private var isShuttingDown = false
    private var onSnapshot: SnapshotHandler?
    private var onActivity: ActivityHandler?
    private var saveActivity: HistoryHandler?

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

    /// `onActivity` shows an event, once. `saveActivity` puts it into the history, and is called again with the same event until that works.
    public func setHandlers(onSnapshot: SnapshotHandler? = nil, onActivity: ActivityHandler? = nil, saveActivity: HistoryHandler? = nil) {
        self.onSnapshot = onSnapshot
        self.onActivity = onActivity
        self.saveActivity = saveActivity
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
        for _ in 0..<50 where isBusy { try? await Task.sleep(for: .milliseconds(100)) }
    }

    /// Whether something is being restored or cleaned up. Files can also wait while nothing is.
    var isBusy: Bool { worker != nil || isSettling }

    public func snapshot() -> EmptiedFilesSnapshot {
        let ignored = Set(store.state.ignored.map(\.version))
        let sorted = files.values.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        return EmptiedFilesSnapshot(files: sorted.filter { !ignored.contains($0.version) }, ignored: sorted.filter { ignored.contains($0.version) },
                                    activeID: active?.file.id, step: step, queued: queue.map(\.file.id), failures: failures,
                                    problem: problem, unfinished: unfinished, lastChecked: lastChecked)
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
        try? await saveHistory()
        await settleUnfinished()
        // The others may have waited for that one.
        if store.state.active == nil { startWorker() }
        guard let watched = await watchedFolders() else { return }
        do {
            let isSearch = searching || system.now() >= nextSearch
            let (found, unread) = try await matches(in: watched, searching: isSearch)
            problem = Self.problem(unread.union(unsearched.filter { folder in watched.contains { folder == $0 || folder.hasPrefix($0 + "/") } }))
            await sort(found, unread: unread)
            if isSearch, unread.isEmpty { try forget(keeping: found) }
        } catch {
            problem = error.localizedDescription
        }
        await emitSnapshot()
    }

    /// A search reads every watched on-demand folder. Between searches only the files already found are looked at again.
    /// Also returns the folders it couldn't look into, watched ones and ones inside them: nothing is known about their files now.
    private func matches(in watched: [String], searching: Bool) async throws -> (found: [String: EmptiedFile], unread: Set<String>) {
        // A folder inside another watched one is covered by it.
        let folders = Set(watched).filter { folder in !watched.contains { folder.hasPrefix($0 + "/") } }.sorted()
        let known = files.values.map(\.path) + sightings.values.map(\.file.path)
        guard !folders.isEmpty, searching || !known.isEmpty else { return ([:], []) }
        let catalog = catalog, started = ContinuousClock.now
        let (found, unread) = try await offloaded {
            let tasks = try catalog.tasks().filter(\.isOnDemand)
            var found: [EmptiedFile] = [], unread: Set<String> = []
            for folder in folders {
                guard LocalFileState(folder) != nil else { unread.insert(folder); continue }
                guard let task = tasks.first(where: { $0.contains(folder) }) else { continue }
                var paths = known.filter { $0.hasPrefix(folder + "/") }
                unread.formUnion(paths.filter { LocalFileState($0) == nil && !LocalFileState.isGone($0) }.map { ($0 as NSString).deletingLastPathComponent })
                if searching {
                    do {
                        let search = try EmptyFileSearch.files(in: folder)
                        paths = search.empty
                        unread.formUnion(search.unread)
                    } catch {
                        unread.insert(folder)
                        continue
                    }
                }
                guard !paths.isEmpty else { continue }
                found += try catalog.withItems(of: task) { items in try paths.compactMap { try EmptiedFile.match(path: $0, task: task, items: items) } }
            }
            return (found, unread)
        }
        if searching {
            // Hourly, sooner when a whole watched folder couldn't be read, and never more than about 1% of the time for a very large
            // one. A folder inside it can stay unreadable for good.
            let seconds = Double((ContinuousClock.now - started).components.seconds)
            nextSearch = system.now().addingTimeInterval(max(unread.isDisjoint(with: folders) ? 3600 : 300, seconds * 100))
            unsearched = unread
            if unread.isEmpty { lastChecked = system.now() }
        }
        return (Dictionary(found.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }), unread)
    }

    private static func problem(_ unread: Set<String>) -> String? {
        // A folder inside another one on the list says nothing new.
        let folders = unread.filter { folder in !unread.contains { folder.hasPrefix($0 + "/") } }
        guard let first = folders.min() else { return nil }
        let name = "“\(URL(fileURLWithPath: first).lastPathComponent)”"
        return switch folders.count {
        case 1: "\(name) can’t be read right now, so it isn’t checked for empty files."
        case 2: "\(name) and another folder can’t be read right now, so they aren’t checked for empty files."
        default: "\(name) and \(folders.count - 1) other folders can’t be read right now, so they aren’t checked for empty files."
        }
    }

    /// Keeps files that are still empty, and confirms new ones once they have been empty for a while.
    private func sort(_ found: [String: EmptiedFile], unread: Set<String>) async {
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
        startWorker()
        await emitSnapshot()
    }

    /// Stops the restores of these files, or all of them.
    public func cancel(_ ids: [String]? = nil) async {
        queue.removeAll { ids?.contains($0.file.id) ?? true }
        if let active, ids?.contains(active.file.id) ?? true { active.task.cancel() }
        await emitSnapshot()
    }

    // MARK: - Restoring

    private func startWorker() {
        if worker == nil, !queue.isEmpty, !isShuttingDown { worker = Task { await self.work() } }
    }

    private func work() async {
        while !isShuttingDown {
            await settleUnfinished()
            // Until the last restore is cleaned up, its record is needed. The next check goes on with the queue.
            guard store.state.active == nil, !queue.isEmpty, !isShuttingDown else { break }
            let (file, source) = queue.removeFirst()
            // It may have its contents again by now.
            guard files[file.id] != nil else { continue }
            let task = Task { await self.run(file, from: source) }
            active = (file, task)
            await emitSnapshot()
            await task.value
            active = nil
            step = nil
        }
        worker = nil
        await emitSnapshot()
    }

    private func run(_ file: EmptiedFile, from source: URL?) async {
        let restorer = restorer
        do {
            try await access.withAccess(to: file.path) {
                let attempt: Result<EmptiedFileRestorer.Outcome, Error>
                do {
                    attempt = .success(try await restorer.restore(file, from: source) { [weak self] step in await self?.report(step) })
                } catch {
                    attempt = .failure(Task.isCancelled ? CancellationError() : error)
                }
                await self.conclude(file, after: attempt)
            }
        } catch {
            // Something else is working on this file, so nothing was started.
            await tellFailure(file, error)
        }
    }

    /// Finishes or undoes a restore that a crash, a missing folder, or an app with the file open interrupted.
    private func settleUnfinished() async {
        guard active == nil, !isSettling else { return }
        guard let record = store.state.active else {
            // Another copy of this app finished it.
            unfinished = nil
            return
        }
        isSettling = true
        defer { isSettling = false }
        do {
            try await access.withAccess(to: record.file.path) { try await self.settleAgain(record) }
        } catch RepairAccessError.busy {
            unfinished = "The restore of “\(record.file.filename)” will be finished when nothing else is working on that file."
        } catch {
            unfinished = "The restore of “\(record.file.filename)” couldn’t be finished yet. It’s tried again every minute. \(error.localizedDescription)"
        }
        await emitSnapshot()
    }

    private func settleAgain(_ record: EmptiedFileRestore) async throws {
        // Only with the lease is it certain that no other copy of this app is working on it.
        guard let current = try store.reload().active, current.workFolder == record.workFolder else {
            unfinished = nil
            return
        }
        if pending.workFolder != current.workFolder { pending = Pending(workFolder: current.workFolder) }
        await cleanUp(current.file, current)
    }

    private func conclude(_ file: EmptiedFile, after attempt: Result<EmptiedFileRestorer.Outcome, Error>) async {
        // Without a record it ended before there was anything to clean up. Another copy of this app may have one for another file.
        let record = store.state.active.flatMap { $0.file.path == file.path ? $0 : nil }
        pending = Pending(workFolder: record?.workFolder, attempt: attempt)
        await cleanUp(file, record)
    }

    /// Needs the lease for the file. Canceling a restore doesn't stop its cleanup.
    private func cleanUp(_ file: EmptiedFile, _ record: EmptiedFileRestore?) async { await Task { await self.settle(file, record) }.value }

    /// The result goes into the history before the restore is forgotten, so that a crash in between can't lose it.
    private func settle(_ file: EmptiedFile, _ record: EmptiedFileRestore?) async {
        let name = file.filename
        do {
            let settlement: EmptiedFileRestorer.Settlement
            if let record { settlement = try await restorer.settle(record) }
            else if case .success? = pending.attempt { settlement = .finished([]) }
            else { settlement = .undone([]) }
            switch settlement {
            case .finished(let notes):
                await tellReturn(file)
                await tell(notes, about: file)
            case .undone(let notes):
                await tellEnd(file, notes)
                await tell(notes, about: file)
            case .folderMissing:
                let folder = record.map { URL(fileURLWithPath: $0.syncedFolder).lastPathComponent } ?? ""
                unfinished = "The restore of “\(name)” will be finished when “\(folder)” is available again."
                return
            case .openElsewhere:
                await tellReturn(file)
                let advice = "Close it in that app. Anything saved there will be kept beside the restored file, and other restores wait until then."
                unfinished = "“\(name)” is restored, but an app still has the old, empty version open. \(advice)"
                await tell(.isOpenElsewhere, .findingDetected, "An app still has the old, empty “\(name)” open.", details: "\(file.path)\n\(advice)")
                return
            }
            if let record {
                try await saveHistory()
                try store.finish(record)
            }
            unfinished = nil
        } catch {
            let isBack = store.state.active?.phase == .placed
            if isBack { await tellReturn(file) }
            let summary = isBack ? "“\(name)” is restored, but the cleanup isn’t finished yet." : "The restore of “\(name)” couldn’t be finished yet."
            unfinished = "\(summary) It’s tried again every minute. \(error.localizedDescription)"
            await tell(.isUnfinished, isBack ? .findingDetected : .requeueFailed, summary, details: "\(file.path)\n\(error.localizedDescription)")
        }
    }

    // MARK: - Telling the result

    private func tellReturn(_ file: EmptiedFile) async {
        files[file.id] = nil
        failures[file.id] = nil
        let note = switch pending.attempt {
        case .success(.downloaded)?: "macOS downloaded its contents."
        case .success(.replaced(isConfirmed: false))?:
            "A new copy with the same contents replaced the empty file. macOS hasn’t passed its name on to Synology Drive yet."
        default: "A new copy with the same contents replaced the empty file."
        }
        let summary = pending.attempt == nil ? "Finished restoring “\(file.filename)” after an interruption." : "Restored “\(file.filename)”."
        await tell(.isBack, .recovery, summary, details: "\(file.path)\n\(note)")
    }

    /// For a restore that changed nothing.
    private func tellEnd(_ file: EmptiedFile, _ notes: [EmptiedFileNote]) async {
        guard pending.told.insert(.isUndone).inserted else { return }
        switch pending.attempt {
        case .failure(is CancellationError)?: break
        case .failure(let error)?: await tellFailure(file, error, notes)
        default: await emit(.requeueFailed, "An interrupted restore of “\(file.filename)” was undone.", details: "\(file.path)\nThe file wasn’t changed.")
        }
    }

    private func tellFailure(_ file: EmptiedFile, _ error: Error, _ notes: [EmptiedFileNote] = []) async {
        failures[file.id] = ([error.localizedDescription] + notes.map(\.text)).joined(separator: " ")
        await emit(.requeueFailed, "“\(file.filename)” couldn’t be restored.", details: "\(file.path)\n\(error.localizedDescription)")
    }

    private func tell(_ notes: [EmptiedFileNote], about file: EmptiedFile) async {
        for note in notes { await tell(.left(note), .findingDetected, note.summary(for: file.filename), details: "\(file.path)\n\(note.text)") }
    }

    private func tell(_ fact: Pending.Fact, _ kind: ActivityKind, _ summary: String, details: String) async {
        guard pending.told.insert(fact).inserted else { return }
        await emit(kind, summary, details: details)
    }

    private func report(_ step: EmptiedFileStep) async {
        self.step = step
        await emitSnapshot()
    }

    private func emit(_ kind: ActivityKind, _ summary: String, details: String) async {
        let event = ActivityEvent(id: UUID(), timestamp: system.now(), kind: kind, summary: summary, details: details)
        unsaved.append(event)
        await onActivity?(event)
        try? await saveHistory()
    }

    private func saveHistory() async throws {
        for event in unsaved {
            try await saveActivity?(event)
            // Not the first one: another call may have saved some of them meanwhile.
            unsaved.removeAll { $0.id == event.id }
        }
    }

    private func emitSnapshot() async { await onSnapshot?(snapshot()) }
}
