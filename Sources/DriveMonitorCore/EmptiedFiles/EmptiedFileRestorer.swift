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

    enum Settlement: Equatable, Sendable {
        /// The restored file has its name.
        case finished
        /// The original was never touched, and nothing was left beside it.
        case undone
        /// The synced folder isn't available, so nothing can be checked yet.
        case waiting
    }

    typealias Report = @Sendable (EmptiedFileStep) async -> Void

    static let tries = 3
    private static let checkInterval = Duration.seconds(5)

    let catalog: SynologyCatalog
    let store: EmptiedFileStore
    let system: EmptiedFileSystem

    func restore(_ file: EmptiedFile, from chosen: URL? = nil, report: Report = { _ in }) async throws -> Outcome {
        await report(.preparing)
        let task = try confirm(file)
        let original = URL(fileURLWithPath: file.path)
        if system.isOnlineOnly(original) {
            try await download(original, size: file.size)
            if LocalFileState(file.path)?.size == file.size { return .downloaded }
        }
        let source = try await findSource(for: file, in: task, chosen: chosen)
        try requireSpace(for: file)
        var record = try store.begin(file, in: task.folder)
        do {
            record.digest = try await stage(source, for: record, report: report)
            let item = try await provenCopy(&record, in: task, report: report)
            await report(.placing)
            // The upload can take hours. Both sides must still be as they were when the file was found.
            _ = try confirm(file)
            guard try await !system.isOpenForWriting(file.path) else {
                throw EmptiedFileError.changed("An app has this file open for writing, so it wasn’t replaced. Close it there and try again.")
            }
            try place(&record)
            await report(.confirming)
            let isConfirmed = await reachesSynology(record, item: item, in: task)
            // It took no space on this Mac before.
            if file.isOnlineOnly, isConfirmed { try? system.clear(original) }
            try? store.finish(record)
            return .replaced(isConfirmed: isConfirmed)
        } catch {
            // Go by what is on disk, not by how far this got: a move can succeed just before the step that records it fails.
            if try settle(store.state.active ?? record) == .finished { return .replaced(isConfirmed: false) }
            throw error
        }
    }

    /// Leaves exactly one file at the original path, however far a restore got. Runs after an error and after a crash.
    func settle(_ record: EmptiedFileRestore) throws -> Settlement {
        let original = URL(fileURLWithPath: record.file.path)
        guard FileManager.default.fileExists(atPath: record.syncedFolder) else { return .waiting }
        let here = LocalFileState(original.path)
        if record.phase == .placing || record.phase == .placed {
            if let here, here.inode == record.copyInode {
                try store.finish(record)
                return .finished
            }
            if here == nil, LocalFileState(record.setAsideURL.path) != nil {
                // The copy was already checked, and Synology Drive has it. If it's gone, the work folder still has the contents.
                let replacement = isOurs(record) ? record.copyURL! : record.stagedURL
                try FileIntegrity.moveExclusively(replacement, original)
                try store.finish(record)
                return .finished
            }
            if here?.inode != record.file.inode, isOurs(record) {
                // Something else has the name now, and this copy may be the last one with the file's contents.
                let name = record.copyURL!.lastPathComponent
                try store.finish(record)
                throw EmptiedFileError.nameTaken(name)
            }
        }
        if let copy = record.copyURL, LocalFileState(copy.path) != nil {
            guard isOurs(record), unlink(copy.path) == 0 else {
                try store.finish(record)
                throw EmptiedFileError.copyLeftBehind(copy.lastPathComponent)
            }
        }
        try store.finish(record)
        return .undone
    }

    // MARK: - Before anything changes

    /// Checks that the file here and Synology's record are both as they were when the file was found.
    @discardableResult
    func confirm(_ file: EmptiedFile) throws -> SynologyCatalog.SyncTask {
        guard let task = try catalog.tasks().first(where: { $0.id == file.taskID && $0.isOnDemand && $0.contains(file.path) }) else {
            throw EmptiedFileError.changed("Synology Drive no longer syncs this folder on this Mac.")
        }
        let current = try catalog.withItems(of: task) { try EmptiedFile.match(path: file.path, task: task, items: $0) }
        guard let current, current.itemID == file.itemID, current.inode == file.inode, current.hash == file.hash else {
            throw EmptiedFileError.changed("This file changed since it was found, so it wasn’t replaced.")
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
        let path = String(file.path.dropFirst(task.folder.count + 1))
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

    /// Publishes copies until one is at Synology with the right contents and survives being cleared. Returns its item there.
    private func provenCopy(_ record: inout EmptiedFileRestore, in task: SynologyCatalog.SyncTask, report: Report) async throws -> Int64 {
        var failure = EmptiedFileError.notKept
        for _ in 0..<Self.tries {
            let copy = try publish(&record)
            await report(.uploading)
            if let item = try await upload(copy, of: record, in: task) {
                await report(.checking)
                if try await survivesClearing(copy, of: record) { return item }
                failure = .notKept
            } else {
                failure = .notUploaded
            }
            guard isOurs(record), unlink(copy.path) == 0 else { throw EmptiedFileError.copyLeftBehind(copy.lastPathComponent) }
        }
        throw failure
    }

    private func publish(_ record: inout EmptiedFileRestore) throws -> URL {
        try Task.checkCancellation()
        let original = URL(fileURLWithPath: record.file.path), folder = original.deletingLastPathComponent()
        let name = RetryNaming.fileName(stem: original.deletingPathExtension().lastPathComponent, extension: original.pathExtension,
                                        now: system.now(), takenNames: Set(try FileManager.default.contentsOfDirectory(atPath: folder.path)))
        let staged = URL(fileURLWithPath: record.workFolder).appendingPathComponent(name)
        guard try FileIdentity.clone(record.stagedURL, to: staged) else { throw EmptiedFileError.storage("The copy couldn’t be prepared. Nothing was changed.") }
        let copy = folder.appendingPathComponent(name)
        record.phase = .published
        record.copyPath = copy.path
        record.copyInode = try FileIntegrity.identity(staged).inode
        try store.save(record)
        try FileIntegrity.moveExclusively(staged, copy)
        return copy
    }

    /// Waits until Synology Drive has the copy, and returns its item there. Nil when the upload failed for good.
    private func upload(_ copy: URL, of record: EmptiedFileRestore, in task: SynologyCatalog.SyncTask) async throws -> Int64? {
        let deadline = deadline(for: record.file.size)
        while true {
            try await system.pause(Self.checkInterval)
            guard isOurs(record) else { throw EmptiedFileError.changed("The new copy was changed or removed while it was uploading, so the file wasn’t replaced.") }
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
            guard system.now() < deadline else { throw EmptiedFileError.timedOut("Synology Drive didn’t finish uploading the new copy.") }
        }
    }

    private func survivesClearing(_ copy: URL, of record: EmptiedFileRestore) async throws -> Bool {
        // When macOS won't clear a file now, such as one kept downloaded, it doesn't empty it on its own either.
        guard try await clears(copy) else { return true }
        try await download(copy, size: record.file.size)
        return try await offloaded { try LocalFileState(copy.path)?.size == record.file.size && FileIntegrity.sha256(copy) == record.digest }
    }

    private func clears(_ url: URL) async throws -> Bool {
        for attempt in 0..<6 {
            if attempt > 0 { try await system.pause(Self.checkInterval) }
            if system.isOnlineOnly(url) { return true }
            try? system.clear(url)
        }
        return system.isOnlineOnly(url)
    }

    private func download(_ url: URL, size: Int64) async throws {
        let deadline = deadline(for: size)
        var checks = 0
        while system.isOnlineOnly(url) {
            guard system.now() < deadline else { throw EmptiedFileError.timedOut("Synology Drive didn’t send the file back.") }
            // Ask again now and then, in case a request was lost.
            if checks.isMultiple(of: 12) { try? system.download(url) }
            checks += 1
            if system.isOnlineOnly(url) { try await system.pause(Self.checkInterval) }
        }
    }

    /// Half an hour, or longer when the file would take that long at 250 KB/s.
    private func deadline(for size: Int64) -> Date { system.now().addingTimeInterval(max(1800, Double(size) / 250_000)) }

    // MARK: - Taking the file's place

    private func place(_ record: inout EmptiedFileRestore) throws {
        guard let copy = record.copyURL else { throw EmptiedFileError.notKept }
        var updated = record
        defer { record = updated }
        try FileIntegrity.coordinated(original: URL(fileURLWithPath: record.file.path), retry: copy) { original, copy in
            guard let here = LocalFileState(original.path), here.isRegular, here.size == 0, here.inode == updated.file.inode,
                  LocalFileState(copy.path)?.inode == updated.copyInode else {
                throw EmptiedFileError.changed("This file changed while it was being restored, so it wasn’t replaced.")
            }
            updated.phase = .placing
            try store.save(updated)
            try FileIntegrity.moveExclusively(original, updated.setAsideURL)
            try FileIntegrity.moveExclusively(copy, original)
            updated.phase = .placed
            try store.save(updated)
        }
    }

    /// Whether Synology Drive recorded the file's name within ten minutes. macOS can hold it back while it finishes with the
    /// old item. The contents are safe either way.
    private func reachesSynology(_ record: EmptiedFileRestore, item id: Int64, in task: SynologyCatalog.SyncTask) async -> Bool {
        let deadline = system.now().addingTimeInterval(600)
        while system.now() < deadline {
            if let status = try? await system.evaluate(record.file.path), EvaluationClassification.classify(status) == .uploaded,
               let item = try? catalog.withItems(of: task, { try $0.item(id: id) }), item.name == record.file.filename { return true }
            guard (try? await system.pause(Self.checkInterval)) != nil else { return false }
        }
        return false
    }

    /// Whether the file at the copy's path is the one this restore put there, without edits. macOS may have emptied it, as it
    /// did the original.
    private func isOurs(_ record: EmptiedFileRestore) -> Bool {
        guard let copy = record.copyPath, let state = LocalFileState(copy), state.isRegular, state.inode == record.copyInode else { return false }
        return [0, record.file.size].contains(state.size) && abs(state.modified.timeIntervalSince(record.file.modified)) <= 2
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
