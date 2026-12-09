import Foundation

/// Settings for the Git permission-loop repair. This is deliberately separate from watched
/// File Provider folders: Synology Drive can sync a Git checkout that is not under CloudStorage.
public struct GitSyncRecoverySettings: Codable, Equatable, Sendable {
    public var isEnabled: Bool
    public var roots: [String]

    public init(isEnabled: Bool = false, roots: [String] = []) {
        self.isEnabled = isEnabled
        self.roots = roots
    }

    public static let disabled = GitSyncRecoverySettings()
}

public enum GitSyncRecoveryState: String, Codable, Equatable, Sendable {
    /// The intent is durable, but the permission change has not been made yet.
    case pending
    /// Owner write was added and Synology has not acknowledged the download.
    case awaitingSynology
    /// The volume was unavailable when the app tried to restore the original permission.
    case restorationPending
    /// The original mode was put back after a confirmed download.
    case restored
    /// No permission change was made, or the file could not be returned to its original mode.
    case failed

    var requiresRestoration: Bool {
        switch self {
        case .pending, .awaitingSynology, .restorationPending: true
        case .restored, .failed: false
        }
    }
}

/// Durable evidence for one temporary permission change. A record must be written before chmod.
public struct GitSyncRecoveryRecord: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID
    public var path: String
    /// The authorized root at the time of the change. Kept so a crash-recovery restore still
    /// works after that root is removed from settings.
    public var root: String
    public var originalMode: UInt16
    public var temporaryMode: UInt16
    public var inode: UInt64
    public var device: UInt64
    public var startedAt: Date
    public var completedAt: Date?
    public var state: GitSyncRecoveryState
    public var message: String?

    public init(
        id: UUID = UUID(),
        path: String,
        root: String,
        originalMode: UInt16,
        temporaryMode: UInt16,
        inode: UInt64,
        device: UInt64,
        startedAt: Date,
        completedAt: Date? = nil,
        state: GitSyncRecoveryState,
        message: String? = nil
    ) {
        self.id = id
        self.path = path
        self.root = root
        self.originalMode = originalMode
        self.temporaryMode = temporaryMode
        self.inode = inode
        self.device = device
        self.startedAt = startedAt
        self.completedAt = completedAt
        self.state = state
        self.message = message
    }
}

public struct GitSyncRecoverySnapshot: Equatable, Sendable {
    public var settings: GitSyncRecoverySettings
    public var records: [GitSyncRecoveryRecord]
    public var activePaths: [String]
    public var isWatching: Bool
    public var lastError: String?

    public init(
        settings: GitSyncRecoverySettings = .disabled,
        records: [GitSyncRecoveryRecord] = [],
        activePaths: [String] = [],
        isWatching: Bool = false,
        lastError: String? = nil
    ) {
        self.settings = settings
        self.records = records
        self.activePaths = activePaths
        self.isWatching = isWatching
        self.lastError = lastError
    }

    public var restoredCount: Int {
        records.filter { $0.state == .restored }.count
    }
}

public enum GitSyncRecoveryError: Error, LocalizedError, Equatable, Sendable {
    case notAGitObjectOrPack(String)
    case unsafePath(String)
    case notOwnedByCurrentUser
    case notRegularFile
    case alreadyWritable
    case invalidGitFile(String)
    case journalUnavailable(String)
    case permissionChangeFailed(String)
    case restorationRefused(String)

    public var errorDescription: String? {
        switch self {
        case .notAGitObjectOrPack(let path):
            "Not a Git object or pack file: \(path)"
        case .unsafePath(let path):
            "The path is outside the configured Git folders or contains a link: \(path)"
        case .notOwnedByCurrentUser:
            "The file is not owned by this macOS user."
        case .notRegularFile:
            "The item is not a regular file."
        case .alreadyWritable:
            "The file is already writable, so changing its permissions would not address this Synology error."
        case .invalidGitFile(let reason):
            "The Git file could not be verified: \(reason)"
        case .journalUnavailable(let reason):
            "Git recovery records could not be saved, so no permissions were changed. \(reason)"
        case .permissionChangeFailed(let reason):
            "The file permissions could not be changed. \(reason)"
        case .restorationRefused(let reason):
            "The original permissions were not restored automatically. \(reason)"
        }
    }
}