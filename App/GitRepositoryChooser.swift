import DriveMonitorCore
import SwiftUI

/// A search belongs to one presentation. Its relative paths and selections live only in the chooser.
@MainActor @Observable
final class GitRepositorySearch: Identifiable {
    enum Phase {
        case searching
        case finished(inaccessible: Int, gitFiles: Int)
        case failed(String)
    }

    struct Entry: Identifiable {
        let url: URL
        let relativePath: String
        var id: URL { url }
    }

    let id = UUID()
    let folder: URL
    private(set) var phase = Phase.searching
    private(set) var entries: [Entry] = []
    var query = ""
    var selection: Set<URL> = []

    init(folder: URL) { self.folder = folder }

    func scan(using discover: @Sendable (URL) async throws -> GitRepositoryDiscoveryResult = GitRepositoryDiscovery.scan(in:)) async {
        do {
            let found = try await discover(folder)
            try Task.checkCancellation()
            let base = folder.standardizedFileURL.pathComponents
            entries = found.repositories.map { url in
                let relative = url.pathComponents.dropFirst(base.count).joined(separator: "/")
                return Entry(url: url, relativePath: relative.isEmpty ? "." : relative)
            }
            phase = .finished(inaccessible: found.inaccessibleCount, gitFiles: found.gitFileCount)
        } catch {
            guard !Task.isCancelled else { return }
            phase = .failed(error.localizedDescription)
        }
    }

    var matches: [Entry] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return term.isEmpty ? entries : entries.filter {
            $0.relativePath.localizedStandardContains(term) || $0.url.lastPathComponent.localizedStandardContains(term)
        }
    }

    func selectedRepositories(in settings: GitSyncRecoverySettings) -> [URL] {
        entries.compactMap { selection.contains($0.url) && !settings.coversRepository($0.url.path) ? $0.url : nil }
    }

    func availableMatches(in settings: GitSyncRecoverySettings) -> [URL] {
        matches.compactMap { settings.coversRepository($0.url.path) ? nil : $0.url }
    }
}

struct GitRepositoryChooser: View {
    @Bindable var search: GitRepositorySearch
    let model: AppModel
    let close: () -> Void
    @State private var saveError: String?
    @State private var coverage: GitFolderCoverage?

    var body: some View {
        let settings = model.gitRecovery.settings
        let selected = search.selectedRepositories(in: settings)
        VStack(alignment: .leading, spacing: 12) {
            Text("Find Repositories").font(.title2.bold()).accessibilityAddTraits(.isHeader)
            Text("Paths are relative to \(search.folder.lastPathComponent). Only the repositories you select will be added.")
                .foregroundStyle(.secondary)
            if let problem = coverage?.problem {
                GitCoverageWarning(text: "Git Sync can’t help in \(search.folder.lastPathComponent). \(problem)")
            }
            switch search.phase {
            case .searching:
                ProgressView("Searching \(search.folder.lastPathComponent)…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .failed(let message):
                ContentUnavailableView("Couldn’t Search Folder", systemImage: "exclamationmark.triangle",
                                       description: Text(model.diagnosticText(message)))
            case .finished(let inaccessible, let gitFiles):
                if inaccessible > 0 {
                    Label("Partial scan. \(inaccessible) \(inaccessible == 1 ? "location couldn’t" : "locations couldn’t") be read.",
                          systemImage: "exclamationmark.triangle")
                }
                if gitFiles > 0 {
                    Label("Skipped \(gitFiles) .git pointer \(gitFiles == 1 ? "file" : "files"). Submodules and linked worktrees use these. Adding the main repository covers their objects.",
                          systemImage: "info.circle")
                }
                if search.entries.isEmpty {
                    ContentUnavailableView("No Repositories Found", systemImage: "folder",
                                           description: Text("Choose a folder containing repositories with a local .git directory."))
                } else {
                    repositoryList(settings: settings)
                }
            }
            if let saveError {
                Label("Couldn’t add the selected repositories. \(model.diagnosticText(saveError))", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red)
            }
            Divider()
            HStack {
                if !search.entries.isEmpty {
                    Text("\(selected.count) selected").foregroundStyle(.secondary).monospacedDigit()
                }
                Spacer()
                Button("Cancel", action: close).keyboardShortcut(.cancelAction)
                Button("Add Selected") {
                    saveError = nil
                    model.addGitRecoveryFolders(selected, repositoriesOnly: true) { result in
                        switch result {
                        case .success: close()
                        case .failure(let error): saveError = error.localizedDescription
                        }
                    }
                }
                .disabled(selected.isEmpty)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20).frame(width: 620, height: 480)
        .disabled(model.savingGitRecovery)
        .interactiveDismissDisabled(model.savingGitRecovery)
        .task { await search.scan() }
        .task {
            let path = search.folder.standardizedFileURL.path
            coverage = await model.gitFolderCoverage(of: [path])[path]
        }
    }

    private func repositoryList(settings: GitSyncRecoverySettings) -> some View {
        let matches = search.matches
        let available = search.availableMatches(in: settings)
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                TextField("Search repository paths", text: $search.query)
                    .textFieldStyle(.roundedBorder)
                Button(search.query.isEmpty ? "Select All" : "Select All Matches") {
                    search.selection.formUnion(available)
                }
                .disabled(available.allSatisfy(search.selection.contains))
            }
            if matches.isEmpty {
                ContentUnavailableView.search(text: search.query)
            } else {
                List(matches) { entry in
                    let path = entry.url.path
                    let parent = settings.coveringFolder(for: path)
                    let covered = parent != nil || settings.repositories.contains(path)
                    HStack {
                        Toggle(isOn: Binding(get: { !covered && search.selection.contains(entry.url) }, set: { value in
                            if value { search.selection.insert(entry.url) } else { search.selection.remove(entry.url) }
                        })) {
                            Text(verbatim: entry.relativePath == "." ? "\(entry.url.lastPathComponent) (chosen folder)" : entry.relativePath)
                                .lineLimit(2).truncationMode(.middle)
                                .help(entry.relativePath)
                        }
                        .toggleStyle(.checkbox).disabled(covered)
                        Spacer()
                        if let parent {
                            Label("Covered by \(URL(fileURLWithPath: parent).lastPathComponent)", systemImage: "checkmark.circle")
                                .font(.caption).foregroundStyle(.secondary)
                        } else if covered {
                            Label("Already added", systemImage: "checkmark.circle")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .listStyle(.bordered(alternatesRowBackgrounds: true))
            }
        }
    }
}

struct GitFolderAdditionView: View {
    let addition: GitFolderAddition
    let model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Label("\(addition.added.count) added", systemImage: addition.added.isEmpty ? "info.circle" : "checkmark.circle")
                Spacer()
                Button { model.dismissGitFolderAddition() } label: {
                    Label("Dismiss", systemImage: "xmark").frame(minWidth: 22, minHeight: 22)
                }
                .labelStyle(.iconOnly).buttonStyle(.borderless).help("Dismiss")
            }
            // "1 added" alone would read as if Git Sync worked there.
            if let warning = addition.warning(coverage: model.gitFolderCoverage) { GitCoverageWarning(text: warning) }
            if addition.covered.count == 1, let (path, parent) = addition.covered.first {
                coveredReason(path, parent)
            } else if !addition.covered.isEmpty {
                DisclosureGroup("\(addition.covered.count) already covered") {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 4) {
                            ForEach(addition.covered.keys.sorted(), id: \.self) { path in
                                if let parent = addition.covered[path] { coveredReason(path, parent) }
                            }
                        }
                    }
                    .frame(maxHeight: 110)
                }
            }
        }
    }

    private func coveredReason(_ path: String, _ parent: String) -> some View {
        let name = model.pathText(path)
        let message = path == parent ? "\(name) is already included." : "\(name) is covered by \(model.pathText(parent))."
        return Text(verbatim: message).foregroundStyle(.secondary).textSelection(.enabled)
    }
}

struct GitCoverageWarning: View {
    let text: String

    var body: some View {
        Label { Text(verbatim: text) } icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
    }
}

extension GitFolderCoverage {
    /// Why Git Sync can't help in the folder. Nil when it can, or when that isn't known.
    var problem: String? {
        switch self {
        case .onDemand: "Synology Drive syncs this folder on demand."
        case .notSynced: "Synology Drive isn’t syncing this folder on this Mac."
        case .synced, .unknown: nil
        }
    }
}

extension GitFolderAddition {
    func warning(coverage: [String: GitFolderCoverage]) -> String? {
        let affected = added.compactMap { path in coverage[path]?.problem.map { (path: path, problem: $0) } }
        guard let first = affected.first else { return nil }
        return affected.count == 1 ? "Git Sync can’t help in \(URL(fileURLWithPath: first.path).lastPathComponent). \(first.problem)"
            : "Git Sync can’t help in \(affected.count) of these folders. The list above says why."
    }
}
