import CryptoKit
import Darwin
import Foundation

/// Gives an emptied file its contents back, through a new copy that Synology Drive uploads and that then takes the file's place.
///
/// Writing into the old file doesn't last: macOS keeps the wrong size it has on record and empties the file again. A new
/// copy gets a new record. macOS now and then gets that one wrong as well, and nothing shows it, so each copy is cleared
/// and downloaded once before it replaces anything.
struct EmptiedFileRestorer: Sendable {
    enum Outcome: Equatable, Sendable {
        /// macOS downloaded the contents after all. Nothing was replaced.
        case downloaded
        /// `isConfirmed` is false when the file is back but Synology Drive hasn't recorded its name yet.
        case replaced(isConfirmed: Bool)
    }

    /// What cleaning up after a restore came to.
    enum Settlement: Equatable, Sendable {
        /// The contents are back.
        case finished([EmptiedFileNote])
        /// The original was never moved.
        case undone([EmptiedFileNote])
        /// The synced folder isn't available, so nothing can be checked yet.
        case folderMissing
        /// The contents are back, but an app can still save to the old, empty file, so it can't be removed yet.
        case openElsewhere
    }

    typealias Report = @Sendable (EmptiedFileStep) async -> Void

    static let tries = 3
    private static let checkInterval = Duration.seconds(5)

    let catalog: SynologyCatalog
    let store: EmptiedFileStore
    let system: EmptiedFileSystem

    /// Only ever moves forward. Whether it succeeds or not, `settle` has to run after it.
    func restore(_ file: EmptiedFile, from chosen: URL? = nil, report: Report = { _ in }) async throws -> Outcome {
        await report(.preparing)
        let task = try await patiently { try confirm(file) }
        let original = URL(fileURLWithPath: file.path)
        if system.isOnlineOnly(original) {
            try await download(original, size: file.size)
            if LocalFileState(file.path)?.size == file.size { return .downloaded }
        }
        let source = try await patiently { try await findSource(for: file, in: task, chosen: chosen) }
        try requireSpace(for: file)
        var record = try store.begin(file, in: task.folder)
        record.digest = try await stage(source, for: record, report: report)
        let copy = try await provenCopy(&record, in: task, report: report)
        try await patiently {
            // For a file that is gone, the question below only gives an error that doesn't say so.
            try confirm(file)
            guard try await !system.isOpenForWriting(file.path) else {
                throw EmptiedFileError.changed("An app has this file open for writing, so it wasn’t replaced. Close it there and try again.")
            }
            // Only now can it no longer be canceled.
            await report(.placing)
            do { try await offloaded { [record] in try place(record, checked: copy.identity) } } catch SynologyCatalogError.busy {
                await report(.checking)
                throw SynologyCatalogError.busy
            }
        }
        await report(.confirming)
        let isConfirmed = await reachesSynology(record, item: copy.item, in: task)
        // It took no space on this Mac before.
        if file.isOnlineOnly, isConfirmed, isUntouched(file.path, record) { try? system.clear(original) }
        return .replaced(isConfirmed: isConfirmed)
    }

    // MARK: - Cleaning up

    /// Finishes a restore or undoes it, however far it got, and removes what it doesn't need anymore. It goes by what is on disk: a
    /// move can succeed just before the step that records it fails. It can run any number of times, because the record stays until
    /// the caller has passed the result on.
    func settle(_ interrupted: EmptiedFileRestore) async throws -> Settlement {
        guard FileManager.default.fileExists(atPath: interrupted.syncedFolder) else { return .folderMissing }
        guard var record = try await offloaded({ try placed(interrupted) }) else { return .undone(try await undo(interrupted)) }
        var notes: [EmptiedFileNote] = []
        if let copy = record.copy, copy.path != record.file.path { notes.append(.nameTaken(copy.name)) }
        if let copy = record.replacedCopy { notes += try await discard(copy, of: record) }
        if !LocalFileState.isGone(record.setAsideURL.path) {
            // It's out of the synced folder, so nothing new opens it. Once no app can save to it, that stays so.
            guard try await !system.isOpenForWriting(record.setAsideURL.path) else { return .openElsewhere }
            record = try await offloaded { [record] in try clearSetAside(record) }
        }
        if let saved = record.savedPath { notes.append(.savedMeanwhile(URL(fileURLWithPath: saved).lastPathComponent)) }
        return .finished(notes)
    }

    /// Makes sure the contents are in the synced folder for good: under the original's name, or beside it when something else has that now.
    /// Nil when the original was never moved, so there is nothing to finish.
    private func placed(_ interrupted: EmptiedFileRestore) throws -> EmptiedFileRestore? {
        guard interrupted.phase != .placed else { return interrupted }
        var record = interrupted
        let original = URL(fileURLWithPath: record.file.path)
        if record.phase == .placing, let copy = record.copy, LocalFileState(original.path)?.inode == copy.inode {
            // It got the name just before the interruption. Anything that happened to it since is the user's.
            record.copy?.path = original.path
        } else if LocalFileState.isGone(record.setAsideURL.path) {
            return nil
        } else if let copy = record.copy, let identity = intactCopy(of: record) {
            if LocalFileState.isGone(original.path) {
                let isPlaced = try FileIntegrity.coordinated(original: original, retry: copy.url) { _, _ in
                    guard try FileIntegrity.identity(copy.url) == identity else { throw EmptiedFileError.changed("The new copy changed just now.") }
                    guard try !hasOtherVersion(record.file) else { return false }
                    try FileIntegrity.moveExclusively(copy.url, original)
                    return true
                }
                if isPlaced { record.copy?.path = original.path }
            }
        } else if !LocalFileState.isGone(record.stagedURL.path) {
            // Something happened to the copy since it was checked. The work folder still has the contents.
            guard try FileIntegrity.sha256(record.stagedURL) == record.digest else { throw EmptiedFileError.storage("Its saved contents are damaged.") }
            // An earlier cleanup that stopped right before the move below already has this file on record. Then the other copy is, too.
            if let copy = record.copy, try copy.inode != FileIntegrity.identity(record.stagedURL).inode { record.replacedCopy = copy }
            try FileManager.default.createDirectory(at: original.deletingLastPathComponent(), withIntermediateDirectories: true)
            let isNameFree = try LocalFileState.isGone(original.path) && !hasOtherVersion(record.file)
            try move(record.stagedURL, to: isNameFree ? original : freeURL(beside: original), for: &record)
        }
        // Otherwise an earlier cleanup already moved the contents to the place on record.
        record.phase = .placed
        try store.save(record)
        return record
    }

    /// Whether Synology Drive has anything else on record under the file's name. While a restore was interrupted, someone may have saved
    /// another version on the NAS that isn't on this Mac yet. An empty one counts as well: they may have emptied the file on purpose.
    private func hasOtherVersion(_ file: EmptiedFile) throws -> Bool {
        let tasks: [SynologyCatalog.SyncTask]
        // In a folder that nothing syncs anymore, there is nothing it could replace.
        do { tasks = try catalog.tasks() } catch SynologyCatalogError.missing { return false }
        guard let task = tasks.first(where: { $0.isOnDemand && $0.contains(file.path) }) else { return false }
        let item = try catalog.withItems(of: task) { try $0.item(at: task.relativePath(of: file.path)) }
        return item.map { $0.hash != file.hash } ?? false
    }

    private func undo(_ record: EmptiedFileRestore) async throws -> [EmptiedFileNote] {
        guard let copy = record.copy else { return [] }
        // With the original in neither place, the copy could be all that's left of the file.
        let isLast = record.phase == .placing && LocalFileState.isGone(record.file.path)
        return try await isLast ? leftovers(of: copy, record) : discard(copy, of: record)
    }

    /// Removes the old, empty file. When an app saved something to it after the swap, that goes beside the restored file instead.
    private func clearSetAside(_ interrupted: EmptiedFileRestore) throws -> EmptiedFileRestore {
        var record = interrupted
        guard let old = LocalFileState(record.setAsideURL.path) else { throw EmptiedFileError.storage("The old, empty file can’t be read.") }
        if old.isRegular, old.size == 0 {
            guard unlink(record.setAsideURL.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        } else {
            let original = URL(fileURLWithPath: record.file.path)
            try FileManager.default.createDirectory(at: original.deletingLastPathComponent(), withIntermediateDirectories: true)
            let place = try freeURL(beside: original)
            record.savedPath = place.path
            try store.save(record)
            try FileIntegrity.moveExclusively(record.setAsideURL, place)
        }
        return record
    }

    /// Removes a copy from beside the original. When it has to stay, because someone changed or moved it or an app can still save to it,
    /// this returns what the user has to know.
    private func discard(_ copy: EmptiedFileRestore.Copy, of record: EmptiedFileRestore) async throws -> [EmptiedFileNote] {
        // Under the original's own name it's the restored file, never a leftover.
        guard copy.path != record.file.path else { return [] }
        // macOS touches a file's metadata at any time. That only means checking it again.
        for _ in 0..<3 where !LocalFileState.isGone(copy.path) {
            let removal = try await offloaded { () throws -> FileIntegrity.Removal in
                guard let checked = replaceableIdentity(of: copy, record) else { return .kept }
                return try FileIntegrity.remove(copy.url, ifStill: checked) { try awaited { try await system.isOpenForWriting(copy.path) } }
            }
            if removal == .removed { return [] }
            if removal == .kept { break }
        }
        return try leftovers(of: copy, record)
    }

    /// What is left of a copy: the file itself, wherever it is now, and whatever has its name.
    private func leftovers(of copy: EmptiedFileRestore.Copy, _ record: EmptiedFileRestore) throws -> [EmptiedFileNote] {
        let namesake = LocalFileState(copy.path), isNameFree = LocalFileState.isGone(copy.path)
        guard namesake?.inode != copy.inode else { return [.copyLeftBehind(copy.name)] }
        var notes: [EmptiedFileNote] = []
        // It moved along when someone renamed its folder, or they moved it. It may be theirs now.
        switch try LocalFileState.place(ofInode: copy.inode, onVolumeOf: record.syncedFolder) {
        case .path(let path):
            let place = URL(fileURLWithPath: path), folder = place.deletingLastPathComponent()
            // In the work folder it's one that never got out of there.
            if LocalFileState(folder.path)?.inode != LocalFileState(record.workFolder)?.inode {
                notes.append(.copyMoved(place.lastPathComponent, folder: folder.lastPathComponent))
            }
        // When the folder it was in is the one that can't be opened, it's most likely still there.
        case .hidden: if namesake != nil || isNameFree { notes.append(.copyMoved(copy.name, folder: nil)) }
        case .gone: break
        }
        // Many apps save by putting a new file in the old one's place.
        if !isNameFree { notes.append(.copyLeftBehind(copy.name)) }
        return notes
    }

    // MARK: - Before anything changes

    /// Checks that the file here and Synology's record are both as they were when the file was found.
    @discardableResult
    func confirm(_ file: EmptiedFile) throws -> SynologyCatalog.SyncTask {
        let task = try syncTask(of: file)
        let current = try catalog.withItems(of: task) { try EmptiedFile.match(path: file.path, task: task, items: $0) }
        guard let current, current.itemID == file.itemID, current.inode == file.inode, current.hash == file.hash else {
            throw EmptiedFileError.changed("This file changed since it was found, so it wasn’t replaced.")
        }
        return task
    }

    private func syncTask(of file: EmptiedFile) throws -> SynologyCatalog.SyncTask {
        guard let task = try catalog.tasks().first(where: { $0.id == file.taskID && $0.isOnDemand && $0.contains(file.path) }) else {
            throw EmptiedFileError.changed("Synology Drive no longer syncs this folder on this Mac.")
        }
        return task
    }

    /// The same contents elsewhere in the synced folder, or the file itself on the NAS when its share is mounted.
    private func findSource(for file: EmptiedFile, in task: SynologyCatalog.SyncTask, chosen: URL?) async throws -> URL {
        if let chosen {
            guard let state = try await offloaded({ LocalFileState(chosen.path) }), state.isRegular else {
                throw EmptiedFileError.changed("The chosen copy can’t be read.")
            }
            guard state.size == file.size else { throw EmptiedFileError.wrongSize(found: state.size, expected: file.size) }
            return chosen
        }
        let copies = try catalog.withItems(of: task) { items in try items.item(id: file.itemID).map(items.copies) ?? [] }
            .map { URL(fileURLWithPath: task.folder).appendingPathComponent($0) }
            .filter { !system.isOnlineOnly($0) }
        let path = task.relativePath(of: file.path)
        let shared = system.mountedFolders(task.shareName).map { URL(fileURLWithPath: $0).appendingPathComponent(task.remotePath).appendingPathComponent(path) }
        let found = try await offloaded {
            (copies + shared).first { url in
                guard let state = LocalFileState(url.path) else { return false }
                return state.isRegular && state.size == file.size
            }
        }
        guard let found else { throw EmptiedFileError.noSource(share: task.shareName) }
        return found
    }

    /// Room for the work copy and for the new file, which macOS downloads again during the check.
    private func requireSpace(for file: EmptiedFile) throws {
        let available = try system.freeSpace(store.root), required = file.size * 2 + DiskSpacePolicy().reserve
        guard available >= required else { throw EmptiedFileError.notEnoughSpace(available: available, required: required) }
    }

    // MARK: - The new copy

    /// Copies the contents into the work folder, reads them back, and returns their SHA-256.
    private func stage(_ source: URL, for record: EmptiedFileRestore, report: Report) async throws -> String {
        let total = record.file.size, staged = record.stagedURL
        let copy = try await offloaded { try FileCopy(from: source, to: staged) }
        var done: Int64 = 0
        await report(.copying(done: 0, total: total))
        while let count = try await offloaded(copy.step) {
            try Task.checkCancellation()
            let percent = done * 100 / total
            done += count
            // Every report redraws the list and the menu, and the copy waits for it.
            if done * 100 / total != percent { await report(.copying(done: done, total: total)) }
        }
        guard done == total else { throw EmptiedFileError.wrongSize(found: done, expected: total) }
        let original = URL(fileURLWithPath: record.file.path)
        return try await offloaded {
            let digest = copy.digest
            guard try FileIntegrity.sha256(staged) == digest else { throw EmptiedFileError.storage("The copy couldn’t be written correctly. Nothing was changed.") }
            try Self.copyAttributes(from: original, to: staged)
            return digest
        }
    }

    /// The dates, permissions, and Finder tags. The file's other attributes belong to macOS's record of the old item.
    private static func copyAttributes(from original: URL, to copy: URL) throws {
        for name in ["com.apple.metadata:_kMDItemUserTags", "com.apple.metadata:kMDItemFinderComment", "com.apple.FinderInfo"] {
            let size = getxattr(original.path, name, nil, 0, 0, XATTR_NOFOLLOW)
            guard size > 0 else { continue }
            var value = [UInt8](repeating: 0, count: size)
            guard getxattr(original.path, name, &value, size, 0, XATTR_NOFOLLOW) == size,
                  setxattr(copy.path, name, value, size, 0, XATTR_NOFOLLOW) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        let attributes = try FileManager.default.attributesOfItem(atPath: original.path)
        let kept: [FileAttributeKey] = [.posixPermissions, .modificationDate]
        try FileManager.default.setAttributes(attributes.filter { kept.contains($0.key) }, ofItemAtPath: copy.path)
        // Last: moving the modification date back can move the creation date along with it.
        try FileManager.default.setAttributes(attributes.filter { $0.key == .creationDate }, ofItemAtPath: copy.path)
    }

    /// Publishes copies until one is at Synology with the right contents and survives being cleared. Returns its item there, and
    /// its identity when its contents were last compared.
    private func provenCopy(_ record: inout EmptiedFileRestore, in task: SynologyCatalog.SyncTask,
                            report: Report) async throws -> (item: Int64, identity: RetryFileIdentity) {
        var failure = EmptiedFileError.notKept
        for _ in 0..<Self.tries {
            let copy = try publish(&record)
            await report(.uploading)
            if let item = try await upload(copy, of: record, in: task) {
                await report(.checking)
                // When macOS won't clear a file now, such as one kept downloaded, it doesn't empty it on its own either.
                if try await clears(copy, of: record) { try await download(copy, size: record.file.size) }
                if let identity = try await offloaded({ [record] in intactCopy(of: record) }) { return (item, identity) }
                failure = .notKept
            } else {
                failure = .notUploaded
            }
            if let copy = record.copy, try await !patiently({ try await discard(copy, of: record) }).isEmpty {
                throw EmptiedFileError.changed("The new copy was changed, moved, or is open in an app, so the file wasn’t replaced.")
            }
        }
        throw failure
    }

    private func publish(_ record: inout EmptiedFileRestore) throws -> URL {
        try Task.checkCancellation()
        let copy = try freeURL(beside: URL(fileURLWithPath: record.file.path))
        let staged = URL(fileURLWithPath: record.workFolder).appendingPathComponent(copy.lastPathComponent)
        guard try FileIdentity.clone(record.stagedURL, to: staged) else { throw EmptiedFileError.storage("The copy couldn’t be prepared. Nothing was changed.") }
        record.phase = .published
        try move(staged, to: copy, for: &record)
        return copy
    }

    private func freeURL(beside original: URL) throws -> URL {
        let folder = original.deletingLastPathComponent()
        let taken = Set(try FileManager.default.contentsOfDirectory(atPath: folder.path))
        return folder.appendingPathComponent(RetryNaming.fileName(stem: original.deletingPathExtension().lastPathComponent, extension: original.pathExtension,
                                                                  now: system.now(), takenNames: taken))
    }

    /// Moves a file out of the work folder. The record names it first, so that after a crash it can be told from any other file.
    private func move(_ file: URL, to target: URL, for record: inout EmptiedFileRestore) throws {
        record.copy = try .init(path: target.path, inode: FileIntegrity.identity(file).inode)
        try store.save(record)
        try FileIntegrity.moveExclusively(file, target)
    }

    /// Waits until Synology Drive has the copy, and returns its item there. Nil when the upload failed for good.
    private func upload(_ copy: URL, of record: EmptiedFileRestore, in task: SynologyCatalog.SyncTask) async throws -> Int64? {
        for _ in 0..<Self.checks(for: record.file.size) {
            try await system.pause(Self.checkInterval)
            guard isUntouched(copy.path, record) else {
                throw EmptiedFileError.changed("The new copy was changed, moved, or removed while it was uploading, so the file wasn’t replaced.")
            }
            // A check that fails says nothing about the upload. The next one may answer.
            let status = try? await system.evaluate(copy.path)
            switch status.map(EvaluationClassification.classify) {
            case .permanentFailure: return nil
            case .uploaded:
                guard case .item(let state) = status, let id = state.itemIdentifier.flatMap({ Int64($0) }),
                      let item = try? catalog.withItems(of: task, { try $0.item(id: id) }),
                      item.size == record.file.size, !item.hash.isEmpty else { break }
                guard item.hash == record.file.hash else { throw EmptiedFileError.differentContents }
                return id
            default: break
            }
        }
        throw EmptiedFileError.timedOut("Synology Drive didn’t finish uploading the new copy.")
    }

    private func clears(_ copy: URL, of record: EmptiedFileRestore) async throws -> Bool {
        for attempt in 0..<6 {
            if attempt > 0 { try await system.pause(Self.checkInterval) }
            if system.isOnlineOnly(copy) { return true }
            // Any other file could be emptied by this.
            if isUntouched(copy.path, record) { try? system.clear(copy) }
        }
        return system.isOnlineOnly(copy)
    }

    private func download(_ url: URL, size: Int64) async throws {
        for check in 0..<Self.checks(for: size) {
            // Ask again now and then, in case a request was lost.
            if check.isMultiple(of: 12), system.isOnlineOnly(url) { try? system.download(url) }
            guard system.isOnlineOnly(url) else { return }
            try await system.pause(Self.checkInterval)
        }
        if system.isOnlineOnly(url) { throw EmptiedFileError.timedOut("Synology Drive didn’t send the file back.") }
    }

    /// Tries again, for half an hour, when macOS or Synology Drive is only too busy to answer. One slow answer mustn't undo an upload that
    /// took hours. `work` has to ask everything anew each time, because the file can change during a wait.
    private func patiently<T>(_ work: () async throws -> T) async throws -> T {
        // Counting checks, as the other limits do, would be far off here: one answer alone can take half a minute.
        let end = system.uptime() + .seconds(1800)
        while system.uptime() < end {
            do { return try await work() } catch where error is MonitoringError || error as? SynologyCatalogError == .busy {
                try await system.pause(Self.checkInterval)
            }
        }
        do { return try await work() } catch is MonitoringError {
            throw EmptiedFileError.timedOut("macOS couldn’t tell whether an app has the file open. A shared folder that doesn’t respond can cause this.")
        } catch SynologyCatalogError.busy {
            throw EmptiedFileError.timedOut("Synology Drive was busy updating its records.")
        }
    }

    /// Time limits are counted in checks. A date would pass while the Mac sleeps, and then a restore would end although nothing is wrong.
    private static func checks(in seconds: Int64) -> Int { Int(seconds / checkInterval.components.seconds) }
    /// Half an hour, or longer when the file would take that long at 250 KB/s.
    private static func checks(for size: Int64) -> Int { checks(in: max(1800, size / 250_000)) }

    // MARK: - Taking the file's place

    /// `checked` is the copy's identity when its contents were compared.
    private func place(_ record: EmptiedFileRestore, checked: RetryFileIdentity) throws {
        guard let copy = record.copy else { throw EmptiedFileError.notKept }
        let original = URL(fileURLWithPath: record.file.path)
        // The accessor gets another location for a file that was moved while this waited. Only the ones on record may be touched.
        try FileIntegrity.coordinated(original: original, retry: copy.url) { _, _ in
            // macOS can touch the copy's metadata at any time, so a difference there only means comparing the contents again.
            guard try FileIntegrity.identity(copy.url) == checked || intactCopy(of: record) != nil else {
                throw EmptiedFileError.changed("The new copy was changed, moved, or removed, so the file wasn’t replaced.")
            }
            // The upload can take hours. This comes last, so that nothing saved here or on the NAS in the meantime is replaced.
            try confirm(record.file)
            var moving = record
            moving.phase = .placing
            try store.save(moving)
            try FileIntegrity.moveExclusively(original, record.setAsideURL)
            try FileIntegrity.moveExclusively(copy.url, original)
            moving.phase = .placed
            moving.copy?.path = original.path
            try store.save(moving)
        }
    }

    /// Whether Synology Drive recorded the new item under the file's name within ten minutes. macOS can hold the name back while it
    /// finishes with the old item. The contents are safe either way.
    private func reachesSynology(_ record: EmptiedFileRestore, item id: Int64, in task: SynologyCatalog.SyncTask) async -> Bool {
        let path = record.file.path
        for _ in 0..<Self.checks(in: 600) {
            // Once someone moved, replaced, or edited the file, this can't be answered anymore.
            guard isUntouched(path, record) else { return false }
            if let status = try? await system.evaluate(path), case .item(let state) = status, state.itemIdentifier == String(id),
               EvaluationClassification.classify(status) == .uploaded,
               let item = try? catalog.withItems(of: task, { try $0.item(at: task.relativePath(of: path)) }), item.id == id { return true }
            guard (try? await system.pause(Self.checkInterval)) != nil else { return false }
        }
        return false
    }

    // MARK: - Telling the copy from other files

    /// Whether the file at `path` still looks like the copy this restore made. macOS may have emptied it, as it did the original.
    /// An edit can keep the size and the date, so this is never enough to delete the file or to put it in the original's place.
    private func isUntouched(_ path: String, _ record: EmptiedFileRestore) -> Bool {
        guard let state = LocalFileState(path), state.isRegular, state.inode == record.copy?.inode else { return false }
        return [0, record.file.size].contains(state.size) && abs(state.modified.timeIntervalSince(record.file.modified)) <= 2
    }

    /// The identity of the copy when it's still the file this restore made and has the right contents. Reads all of it.
    private func intactCopy(of record: EmptiedFileRestore) -> RetryFileIdentity? {
        guard let copy = record.copy, !system.isOnlineOnly(copy.url) else { return nil }
        // An edit during the read can keep the size and the date, but not the change time. macOS updates that one too, so read again.
        for _ in 0..<3 {
            guard let identity = ownIdentity(of: copy), hasContents(copy, record) else { return nil }
            if (try? FileIntegrity.identity(copy.url)) == identity { return identity }
        }
        return nil
    }

    /// The identity a copy had when nothing in it was worth keeping: it has the restored contents, here or at Synology, or none at all.
    /// It may have changed since. The deletion compares the identity once more.
    private func replaceableIdentity(of copy: EmptiedFileRestore.Copy, _ record: EmptiedFileRestore) -> RetryFileIdentity? {
        guard let identity = ownIdentity(of: copy) else { return nil }
        let isElsewhere = identity.fileSize == 0 || system.isOnlineOnly(copy.url)
        return (isElsewhere ? isSameAtSynology(copy, record) : hasContents(copy, record)) ? identity : nil
    }

    private func ownIdentity(of copy: EmptiedFileRestore.Copy) -> RetryFileIdentity? {
        guard let identity = try? FileIntegrity.identity(copy.url), identity.exists, identity.inode == copy.inode else { return nil }
        return identity
    }

    private func hasContents(_ copy: EmptiedFileRestore.Copy, _ record: EmptiedFileRestore) -> Bool {
        guard let digest = record.digest else { return false }
        return (try? FileIntegrity.sha256(copy.url)) == digest
    }

    /// For a copy whose contents aren't on this Mac: whether Synology has the restored contents for it, or there are none.
    private func isSameAtSynology(_ copy: EmptiedFileRestore.Copy, _ record: EmptiedFileRestore) -> Bool {
        do {
            let task = try syncTask(of: record.file)
            let item = try catalog.withItems(of: task) { try $0.item(at: task.relativePath(of: copy.path)) }
            return item.map { $0.size == 0 || $0.hash == record.file.hash } ?? !system.isOnlineOnly(copy.url)
        } catch {
            return false
        }
    }
}

/// Copies one file in steps, so a restore can show progress and stop in between. Only one step runs at a time.
private final class FileCopy: @unchecked Sendable {
    private let input: FileHandle
    private let output: FileHandle
    private var hasher = SHA256()

    init(from source: URL, to destination: URL) throws {
        input = try FileHandle(forReadingFrom: source)
        let descriptor = open(destination.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        output = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    /// The number of bytes copied, or nil at the end.
    func step() throws -> Int64? {
        guard let data = try input.read(upToCount: 8 << 20), !data.isEmpty else {
            try output.synchronize()
            return nil
        }
        try output.write(contentsOf: data)
        hasher.update(data: data)
        return Int64(data.count)
    }

    var digest: String { hasher.finalize().map { String(format: "%02x", $0) }.joined() }
}
