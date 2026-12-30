import AppKit
import DriveMonitorCore
import SwiftUI

/// Files that are empty on this Mac but not on the NAS, and what a restore is doing.
struct EmptiedFilesList: View {
    let model: AppModel
    let search: String

    private var snapshot: EmptiedFilesSnapshot { model.emptiedFiles }

    private func matching(_ files: [EmptiedFile]) -> [EmptiedFile] {
        search.isEmpty ? files : files.filter { $0.path.localizedCaseInsensitiveContains(search) }
    }

    var body: some View {
        let files = matching(snapshot.files), ignored = matching(snapshot.ignored)
        VStack(spacing: 0) {
            if !files.isEmpty {
                restoreBar(files)
                Divider()
            }
            List {
                if let unfinished = snapshot.unfinished {
                    NoticeView(symbol: "exclamationmark.triangle.fill", tint: .orange, text: model.diagnosticText(unfinished))
                }
                if let problem = snapshot.problem, !files.isEmpty || !ignored.isEmpty {
                    NoticeView(symbol: "exclamationmark.triangle.fill", tint: .orange, text: model.diagnosticText(problem))
                }
                ForEach(files) { EmptiedFileRow(model: model, file: $0, isIgnored: false) }
                if !ignored.isEmpty {
                    Section("Ignored") {
                        ForEach(ignored) { EmptiedFileRow(model: model, file: $0, isIgnored: true) }
                    }
                }
            }
            .overlay { if files.isEmpty && ignored.isEmpty { emptyState } }
        }
    }

    /// No `fixedSize` on the text, for the same reason as in the setup review bar.
    private func restoreBar(_ files: [EmptiedFile]) -> some View {
        HStack(spacing: 12) {
            Image(systemName: ActivityFilter.emptied.symbolName).foregroundStyle(.tint).accessibilityHidden(true)
            Text("macOS emptied these files on this Mac, but their contents are still on the NAS. Don’t save into them or delete them. Restore puts the contents back.")
                .font(.callout)
            Spacer()
            if snapshot.activeID != nil || !snapshot.queued.isEmpty {
                Button("Cancel All") { model.cancelEmptiedFileRestores() }
            } else if files.count > 1 {
                Button("Restore All") { model.restoreEmptiedFiles(files.map(\.id)) }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(.bar)
    }

    @ViewBuilder private var emptyState: some View {
        if !search.isEmpty {
            ContentUnavailableView.search(text: search)
        } else if let problem = snapshot.problem {
            // An empty list would claim that every file is fine.
            ContentUnavailableView("Can’t Check for Empty Files", systemImage: "exclamationmark.triangle", description: Text(model.diagnosticText(problem)))
        } else {
            ContentUnavailableView {
                Label(ActivityFilter.emptied.emptyTitle, systemImage: ActivityFilter.emptied.symbolName)
            } description: {
                Text(ActivityFilter.emptied.emptyDescription)
                Text(snapshot.lastChecked.map { "Last checked \($0.formatted(date: .abbreviated, time: .shortened))." } ?? "Not checked yet.")
            }
        }
    }
}

struct EmptiedFileRow: View {
    let model: AppModel
    let file: EmptiedFile
    let isIgnored: Bool

    private var isActive: Bool { model.emptiedFiles.activeID == file.id }
    private var isRestoring: Bool { model.emptiedFiles.isRestoring(file.id) }
    private var failure: String? { isRestoring ? nil : model.emptiedFiles.failures[file.id] }
    private var size: String { ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file) }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(nsImage: TypeIcons.icon(for: file.filename))
                .resizable().frame(width: 32, height: 32).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(file.filename).font(.headline).help(model.pathText(file.path))
                Text("\(model.fileLocation(file.path)) · \(size) on the NAS")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                status
            }
            Spacer()
            HStack(spacing: 8) {
                if isRestoring {
                    Button("Cancel") { model.cancelEmptiedFileRestores([file.id]) }
                        .disabled(isActive && model.emptiedFiles.step?.canStop == false)
                        .accessibilityLabel("Cancel restoring \(file.filename)")
                } else if isIgnored {
                    Button("Stop Ignoring") { model.setEmptiedFilesIgnored(false, ids: [file.id]) }
                        .accessibilityLabel("Stop ignoring \(file.filename)")
                } else {
                    Button("Restore") { model.restoreEmptiedFiles([file.id]) }
                        .accessibilityLabel("Restore \(file.filename)")
                }
                Menu {
                    actions
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("More actions for \(file.filename)")
            }
        }
        .controlSize(.small)
        .padding(.vertical, 4)
        .contextMenu { actions }
    }

    @ViewBuilder private var status: some View {
        if isActive, let step = model.emptiedFiles.step {
            if case .copying(let done, let total) = step {
                ProgressView(value: Double(done), total: Double(max(1, total))) { Text(step.text).font(.callout) }
                    .frame(maxWidth: 260)
            } else {
                HStack(spacing: 6) {
                    ProgressView().accessibilityHidden(true)
                    Text(step.text).font(.callout)
                }
            }
        } else if isRestoring {
            Label("Waiting", systemImage: "clock").font(.callout).foregroundStyle(.secondary)
        } else if let failure {
            Label {
                Text(model.diagnosticText(failure)).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
            .font(.callout)
            Button("Choose a Copy…") { chooseCopy() }.accessibilityLabel("Choose a copy of \(file.filename)")
        }
    }

    @ViewBuilder private var actions: some View {
        if !isRestoring && !isIgnored {
            Button("Restore") { model.restoreEmptiedFiles([file.id]) }
            Button("Restore from a Copy…") { chooseCopy() }
            Divider()
        }
        Button("Reveal in Finder") { Finder.reveal(file.path) }
        if isIgnored {
            Button("Stop Ignoring") { model.setEmptiedFilesIgnored(false, ids: [file.id]) }
        } else {
            Button("Ignore") { model.setEmptiedFilesIgnored(true, ids: [file.id]) }
        }
    }

    private func chooseCopy() {
        let panel = NSOpenPanel()
        panel.title = "Choose a Copy"
        panel.message = "Choose a file with the same contents as “\(file.filename)” (\(size)). It won’t be changed."
        panel.prompt = "Restore"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        model.restoreEmptiedFiles([file.id], from: url)
    }
}

/// Takes the place of file details in the inspector, because every file in this list has the same story.
struct EmptiedFilesInfo: View {
    var body: some View {
        Form {
            Section("Why Files Turn Up Empty") {
                paragraph("For some files macOS records a size of 0 bytes, although Synology Drive has the right one. Nothing shows until macOS removes a file’s contents to free up space and downloads them again: the file then comes back empty.")
                paragraph("The file on the NAS isn’t affected. Downloading it again doesn’t help, because macOS keeps the wrong size.")
            }
            Section("What Restore Does") {
                paragraph("It takes the contents from the shared folder on the NAS or from an identical file on this Mac, and has Synology Drive upload them as a new copy.")
                paragraph("It then clears that copy, downloads it again, and compares it, so you know the contents will last. Only then does the copy take the empty file’s place.")
            }
            Section("Good to Know") {
                paragraph("Leave an empty file alone until it’s restored. Saving into it or deleting it would change the file on the NAS too.")
                paragraph("Connect to the shared folder in Finder first, so there is a copy to restore from.")
                paragraph("Synology Drive sees the restored file as a new one, so its version history may start over.")
                paragraph("A file with the wrong size on record looks normal until macOS empties it, so it can’t be listed any earlier.")
            }
        }
        .formStyle(.grouped)
    }

    private func paragraph(_ text: String) -> some View {
        Text(text).fixedSize(horizontal: false, vertical: true)
    }
}

extension EmptiedFileStep {
    var text: String {
        switch self {
        case .preparing: "Looking for a copy…"
        case .copying(let done, let total): "Copying… \((Double(done) / Double(max(1, total))).formatted(.percent.precision(.fractionLength(0))))"
        case .uploading: "Uploading the new copy…"
        case .checking: "Checking that the new copy keeps its contents…"
        case .placing: "Replacing the empty file…"
        case .confirming: "Restored. Waiting for Synology Drive to record it…"
        }
    }

    /// Once the new copy takes the file's place, there is nothing left to stop.
    var canStop: Bool { self != .placing && self != .confirming }
}
