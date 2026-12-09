import AppKit
import Foundation

@MainActor
public enum FolderPicking {
    public static func pickFolder() -> URL? {
        let panel = NSOpenPanel()
        panel.title = "Choose a Folder to Watch"
        panel.message = "Choose a folder inside Synology Drive. Nested folders are included."
        panel.prompt = "Watch Folder"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.directoryURL = suggestedDirectory()
        // The panel keeps a weak reference; this local keeps the validator alive while it runs.
        let validator = CloudStorageValidator(root: cloudStorage.resolvingSymlinksInPath().path)
        panel.delegate = validator
        NSApp?.activate()
        let result = panel.runModal()
        panel.delegate = nil
        return result == .OK ? panel.url : nil
    }

    /// Git recovery has its own scope. Classic Synology Drive sync folders may live outside
    /// `~/Library/CloudStorage`, so this picker intentionally has no CloudStorage validator.
    public static func pickGitRecoveryFolder() -> URL? {
        gitFolders(title: "Choose a Git Folder", message: "Include current and future repositories in this folder and its subfolders.",
                   prompt: "Add Folder", multiple: false).first
    }

    public static func pickGitRecoveryFolders() -> [URL] {
        gitFolders(title: "Choose Git Folders", message: "Include current and future repositories in each folder and its subfolders.",
                   prompt: "Add Folders", multiple: true)
    }

    static func pickGitSearchFolder() -> URL? {
        gitFolders(title: "Find Repositories", message: "Choose a folder to search. You can then select individual repositories to add.",
                   prompt: "Search", multiple: false).first
    }

    private static func gitFolders(title: String, message: String, prompt: String, multiple: Bool) -> [URL] {
        let panel = NSOpenPanel()
        panel.title = title
        panel.message = message
        panel.prompt = prompt
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = multiple
        panel.resolvesAliases = false
        panel.canCreateDirectories = false
        panel.directoryURL = URL(fileURLWithPath: "/Volumes", isDirectory: true)
        NSApp?.activate()
        return panel.runModal() == .OK ? panel.urls : []
    }

    public static func exportDiagnostic(_ text: String) throws {
        let panel = NSSavePanel()
        panel.title = "Export Diagnostic"
        panel.nameFieldStringValue = "Synology Drive Unstuckerator Diagnostic.txt"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard !url.resolvingSymlinksInPath().pathComponents.contains("CloudStorage") else {
            throw DiagnosticExportError.syncedDestination
        }
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    /// Synology Drive folders live under ~/Library/CloudStorage; others are not uploaded by Drive. Every way of
    /// adding a folder (the panel, drag and drop) uses this, so none can watch an ordinary local folder.
    nonisolated public static func rejection(for url: URL) -> String? {
        let root = cloudStorage.resolvingSymlinksInPath().path
        guard !url.resolvingSymlinksInPath().path.hasPrefix(root + "/") else { return nil }
        let error = FolderChoiceError.outsideCloudStorage
        return [error.errorDescription, error.recoverySuggestion].compactMap { $0 }.joined(separator: " ")
    }

    nonisolated static var cloudStorage: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/CloudStorage", isDirectory: true)
    }

    /// Opens on the Synology Drive folder when there is exactly one, so most people choose in one step.
    private static func suggestedDirectory() -> URL? {
        let root = cloudStorage
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return nil }
        let synology = names.filter { $0.hasPrefix("SynologyDrive") }.sorted()
        return synology.count == 1 ? root.appendingPathComponent(synology[0], isDirectory: true) : root
    }
}

/// Synology Drive's File Provider folders live under ~/Library/CloudStorage. Other folders are not
/// uploaded by Drive, so watching them would only produce provider errors.
private final class CloudStorageValidator: NSObject, NSOpenSavePanelDelegate {
    let root: String
    init(root: String) { self.root = root }

    func panel(_ sender: Any, validate url: URL) throws {
        guard FolderPicking.rejection(for: url) == nil else { throw FolderChoiceError.outsideCloudStorage }
    }
}

private enum FolderChoiceError: LocalizedError {
    case outsideCloudStorage
    var errorDescription: String? { "Choose a folder inside Synology Drive." }
    var recoverySuggestion: String? {
        "Synology Drive folders are in Library/CloudStorage in your home folder. Folders elsewhere aren’t uploaded by Synology Drive, so they can’t have this upload problem."
    }
}

private enum DiagnosticExportError: LocalizedError {
    case syncedDestination
    var errorDescription: String? { "Choose an export location outside Library/CloudStorage." }
}
