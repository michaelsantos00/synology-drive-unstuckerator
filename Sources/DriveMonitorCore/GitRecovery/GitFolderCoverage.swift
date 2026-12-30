import Foundation

/// Whether Git Sync can do anything in a folder. It acts on errors that Synology's own sync engine logs, and that engine
/// handles only folders kept fully on this Mac. On-demand folders belong to macOS's File Provider.
public enum GitFolderCoverage: Equatable, Sendable {
    case synced
    case onDemand
    case notSynced
    /// Synology's sync tasks couldn't be read, so there is nothing to say about the folder.
    case unknown

    /// `tasks` is nil when Synology's records couldn't be read.
    public static func of(_ path: String, tasks: [SynologyCatalog.SyncTask]?, cloudStorage: String = defaultCloudStorage) -> Self {
        guard let tasks else { return path.hasPrefix(cloudStorage + "/SynologyDrive") ? .onDemand : .unknown }
        // A folder above a synced one covers the repositories inside it.
        let related = tasks.filter { $0.contains(path) || $0.folder.hasPrefix(path + "/") }
        if related.contains(where: { !$0.isOnDemand }) { return .synced }
        return related.isEmpty ? .notSynced : .onDemand
    }

    public static var defaultCloudStorage: String {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/CloudStorage").path
    }
}
