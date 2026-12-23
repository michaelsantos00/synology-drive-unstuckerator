import Foundation

/// A repair waiting in Recovery with nothing left to choose between: its copies are gone, and a newer file has
/// taken the original's place. Local evidence only; the caller must still see Synology report that file uploaded.
public enum SupersededRepair {
    /// The newer file at the original path, or nil when the repair still needs the user's decision.
    /// A copy that cannot be checked counts as present, so uncertainty always keeps the review open.
    public static func newerFile(for record: RequeueJournal, among records: [RequeueJournal], undoRoot: URL) -> RetryFileIdentity? {
        let original = URL(fileURLWithPath: record.source.canonicalPath)
        guard record.phase == .recoveryRequired, record.finding != nil, record.archiveID == nil,
              let publishedPath = record.publishedPath, publishedPath != record.source.canonicalPath,
              let current = try? FileIntegrity.identity(original), current.exists,
              // An older file here can be Synology putting back the server's version, which the user should see.
              current.modificationTime > record.source.modificationTime,
              [publishedPath, record.stagedPath].compactMap({ $0 }).allSatisfy(isGone),
              !records.contains(where: { $0.id != record.id && $0.source.canonicalPath == record.source.canonicalPath && $0.requiresRecovery }),
              // An interrupted recovery choice may already have moved a copy into retained storage.
              let archives = try? UndoArchive.inventory(in: undoRoot),
              !archives.records.contains(where: { $0.operationID == record.id }) else { return nil }
        return current
    }

    private static func isGone(_ path: String) -> Bool {
        (try? FileIntegrity.identity(URL(fileURLWithPath: path)))?.exists == false
    }

    /// Which copies a stopped repair left in the folder, from what is there now.
    static func remainingCopies(original: URL, retry: URL) -> String {
        guard let original = try? FileIntegrity.identity(original).exists,
              let retry = try? FileIntegrity.identity(retry).exists else {
            return "The remaining copies could not be checked."
        }
        return switch (original, retry) {
        case (true, true): "The current file and the repair copy are both still in the folder."
        case (true, false): "The current file is still in the folder; the repair copy is not."
        case (false, true): "The repair copy is still in the folder; the original is not."
        case (false, false): "Neither the original nor the repair copy is in the folder."
        }
    }
}
