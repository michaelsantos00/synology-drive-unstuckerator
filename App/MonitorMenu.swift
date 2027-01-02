import AppKit
import DriveMonitorCore
import ServiceManagement
import SwiftUI

public enum FindingQueue: String, CaseIterable, Identifiable {
    case attention = "Attention", checking = "Checking", repairing = "Repairing", recent = "Recent"
    public var id: String { rawValue }
    public func includes(_ finding: FindingSnapshot) -> Bool {
        switch self {
        case .attention: [.actionable, .existingNeedsReview, .requeueFailed, .recoveryRequired, .compatibilityBlocked].contains(finding.disposition)
            || finding.finalNameFailed
        case .checking: finding.disposition == .observing
        case .repairing: [.requeuePreparing, .requeueUploading].contains(finding.disposition)
        // Earlier versions are history, not outcomes; Activity lists them separately.
        case .recent: [.requeueSucceeded, .resolved].contains(finding.disposition) && !finding.finalNameFailed
        }
    }
}

/// The menu-bar menu. It is a native menu, so it sizes, highlights, and dismisses like every other menu bar item.
/// State comes first, then the files that need a decision, the other queues, and the app commands.
public struct MonitorMenu: View {
    @Bindable var model: AppModel
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openWindow) private var openWindow
    /// Enough files to act on from the menu; the rest are one click away in Activity.
    private static let attentionLimit = 5
    private static let queueLimit = 10
    public init(model: AppModel) { self.model = model }

    public var body: some View {
        Section {
            // A disabled item keeps the symbol, so the state never relies on the menu-bar badge alone.
            Button(model.statusTitle, systemImage: statusSymbol) {}.disabled(true)
            if !model.needsRootConfirmation && !model.isRestoring {
                Text(contextLine).help(model.automaticScopeText)
            }
        }
        if model.isRestoring {
            // Saved folders are still loading; only the app commands apply.
        } else if model.needsRootConfirmation {
            setupSection
        } else {
            notices
            attentionSection
            Section {
                ForEach([FindingQueue.checking, .repairing, .recent]) { queue in
                    QueueMenu(model: model, queue: queue, limit: Self.queueLimit)
                }
            }
            Section {
                // One item whose title and action switch, so its shortcut stays predictable.
                Button(model.isScanning ? "Stop Scan" : "Scan Now", systemImage: model.isScanning ? "stop.fill" : "arrow.clockwise") {
                    model.isScanning ? model.cancelScan() : model.scanNow()
                }
                .keyboardShortcut(model.isScanning ? "." : "r", modifiers: .command)
                .disabled(!model.isScanning && model.savingConfiguration)
                Button(model.isPaused ? "Resume Monitoring" : "Pause Monitoring", systemImage: model.isPaused ? "play.fill" : "pause.fill") {
                    model.togglePause()
                }
                .disabled(model.changingMonitoring || model.savingConfiguration || model.savingAutomaticSetting)
            }
        }
        Section {
            Button("Open Activity…", systemImage: "list.bullet.rectangle") { showActivity() }
            Button("Settings…", systemImage: "gearshape") { NSApp.activate(); openSettings() }
                .keyboardShortcut(",", modifiers: .command)
        }
        Section {
            Button("About Synology Drive Unstuckerator") {
                NSApp.activate()
                NSApp.orderFrontStandardAboutPanel(nil)
            }
            Button("Check for Updates on GitHub…") { NSWorkspace.shared.open(AppLinks.releases) }
            // Let the menu finish closing before the alert takes over the run loop.
            Button("Clear Unprotected History…") { Task { @MainActor in confirmClearHistory() } }
        }
        Button("Quit Synology Drive Unstuckerator") { NSApp.terminate(nil) }
            .keyboardShortcut("q", modifiers: .command)
    }

    private var statusSymbol: String {
        if model.isScanning || model.isRestoring { return "arrow.triangle.2.circlepath" }
        if model.needsRootConfirmation { return "folder.badge.plus" }
        if model.status == .healthy && model.lastScanDate == nil { return "clock" }
        return model.status.filledSymbolName
    }

    /// An absolute time, so the line stays true however long ago the menu was last redrawn.
    private var contextLine: String {
        let checked: String
        if let date = model.lastScanDate {
            checked = "Checked " + (Calendar.current.isDateInToday(date)
                ? date.formatted(date: .omitted, time: .shortened)
                : date.formatted(.dateTime.month(.abbreviated).day().hour().minute()))
        } else {
            checked = "Not checked yet"
        }
        return [MenuText.truncated(model.watchedFolderSummary, limit: 36), checked, model.automaticSummary].joined(separator: " · ")
    }

    private var setupSection: some View {
        Section {
            MenuNote(text: "Pick a folder inside Synology Drive. Nested folders are included, and auto-fix starts off.")
            if let error = model.lastErrorText {
                MenuNote(symbol: "exclamationmark.octagon.fill", text: error)
            }
            Button("Choose Folder…", systemImage: "folder.badge.plus") { present(.welcome) }
        }
    }

    @ViewBuilder private var notices: some View {
        let emptied = model.emptiedFiles.files.count
        if !model.unreadableOperationFiles.isEmpty || model.rootAvailabilityText != nil || emptied > 0
            || model.interruptedDownloadsText != nil || model.lowDiskWarning != nil || model.lastErrorText != nil {
            Section {
                if !model.unreadableOperationFiles.isEmpty {
                    MenuNote(symbol: "lock.trianglebadge.exclamationmark",
                             text: "Repair is blocked by unreadable operation records. Monitoring continues.")
                    Button("Review Retained Files…") { showActivity(filter: .recovery) }
                }
                if let text = model.rootAvailabilityText {
                    MenuNote(symbol: "externaldrive.badge.exclamationmark", text: text)
                }
                if emptied > 0 {
                    MenuNote(symbol: ActivityFilter.emptied.symbolName,
                             text: "\(emptied == 1 ? "1 file is" : "\(emptied) files are") empty on this Mac, but not on the NAS.")
                    Button("Review Empty Files…") { showActivity(filter: .emptied) }
                }
                if let text = model.interruptedDownloadsText {
                    MenuNote(symbol: "arrow.down.circle", text: text)
                    Button("Don’t Download Again") { model.stopInterruptedDownloads() }
                }
                if let warning = model.lowDiskWarning {
                    MenuNote(symbol: "internaldrive", text: warning)
                }
                if let error = model.lastErrorText {
                    MenuNote(symbol: "exclamationmark.octagon.fill", text: model.diagnosticText(error))
                    Button("Dismiss Error") { model.dismissError() }
                }
            }
        }
    }

    @ViewBuilder private var attentionSection: some View {
        let attention = model.queueFindings(.attention)
        if !attention.isEmpty {
            Section("Needs Attention") {
                ForEach(attention.prefix(Self.attentionLimit)) { finding in
                    FindingMenu(model: model, finding: finding)
                }
                if attention.count > Self.attentionLimit {
                    Button("Show All \(attention.count.formatted()) in Activity…") { showActivity(filter: .needsAttention) }
                }
            }
        }
    }

    private func present(_ window: AppWindowID) {
        model.installWindowPresenter(openWindow)
        model.present(window)
    }

    private func showActivity(filter: ActivityFilter? = nil) {
        model.installWindowPresenter(openWindow)
        model.showActivity(filter: filter)
    }

    /// An app-modal alert: the menu is already closed, and a menu-bar app has no window to attach a sheet to.
    private func confirmClearHistory() {
        let alert = NSAlert()
        alert.messageText = "Clear unprotected history?"
        alert.informativeText = "Active repairs, recovery files, and Undo records stay available. Ignored files and files found at setup keep their status."
        alert.addButton(withTitle: "Clear History").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        NSApp.activate()
        if alert.runModal() == .alertFirstButtonReturn { model.resetQueue() }
    }
}

enum AppLinks {
    static let releases = URL(string: "https://github.com/michaelsantos00/synology-drive-unstuckerator/releases")!
}

extension AppModel {
    /// The menu-bar label installs this at launch; menu items that open windows install it too in case it did not.
    func installWindowPresenter(_ openWindow: OpenWindowAction) {
        if windowPresenter == nil { windowPresenter = { openWindow(id: $0.rawValue) } }
    }
}

/// A queue as one item with its count. Its files are a submenu, so a long queue never stretches the menu.
struct QueueMenu: View {
    @Bindable var model: AppModel
    let queue: FindingQueue
    let limit: Int
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let findings = model.queueFindings(queue)
        let filter = ActivityFilter(queue: queue)
        let title = "\(filter.title) (\(findings.count.formatted()))"
        if findings.isEmpty {
            Button(title, systemImage: filter.symbolName) {}.disabled(true)
        } else {
            Menu {
                ForEach(findings.prefix(limit)) { finding in
                    FindingMenu(model: model, finding: finding)
                }
                Divider()
                Button(findings.count > limit ? "Show All \(findings.count.formatted()) in Activity…" : "Show in Activity…") {
                    model.installWindowPresenter(openWindow)
                    model.showActivity(filter: filter)
                }
            } label: {
                Label(title, systemImage: filter.symbolName)
            }
        }
    }
}

/// One file as a submenu: what is happening to it, then its actions, so nothing depends on hovering a row.
struct FindingMenu: View {
    @Bindable var model: AppModel
    let finding: FindingSnapshot
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Menu {
            Text(statusLine)
            Text(MenuText.truncated("\(model.fileLocation(finding.canonicalPath)) · \(finding.sizeText)", limit: 56))
            if let blockReason {
                // The only visible reason Fix is unavailable.
                MenuNote(text: blockReason)
            }
            Divider()
            Button("Show Details in Activity…") {
                model.installWindowPresenter(openWindow)
                model.showActivity(selecting: finding.id)
            }
            if blockReason != nil {
                // Fix stays in its usual place while it cannot run, so the reason above has something to explain.
                Button(model.fileActionTitle(finding)) {}.disabled(true)
            }
            FindingActions(model: model, finding: finding)
        } label: {
            Label(MenuText.truncated(finding.filename), systemImage: finding.statusSymbol)
        }
        .help("\(finding.filename)\n\(model.pathText(finding.canonicalPath))")
    }

    private var statusLine: String {
        finding.disposition == .observing && finding.errorCode == -2005
            ? "\(finding.statusText) · check \(finding.confirmationCount) of 2" : finding.statusText
    }

    /// Why Fix is unavailable, shown where the menu offers Fix but cannot run it.
    private var blockReason: String? {
        guard !model.canRequeue(finding),
              [.observing, .actionable, .existingNeedsReview, .compatibilityBlocked].contains(finding.disposition) else { return nil }
        return model.repairBlockReason(finding)
    }
}

/// A notice as menu text. Menus do not wrap, so it becomes short lines, with its symbol on the first.
struct MenuNote: View {
    var symbol: String?
    let text: String

    var body: some View {
        let lines = MenuText.wrapped(text)
        ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
            if index == 0, let symbol {
                Button(line, systemImage: symbol) {}.disabled(true)
            } else {
                Text(line)
            }
        }
    }
}

/// Menus neither wrap nor truncate, so text is shaped before it becomes an item.
enum MenuText {
    /// Keeps both ends, so a file's extension and a folder's last name stay readable.
    static func truncated(_ text: String, limit: Int = 48) -> String {
        guard text.count > limit, limit > 1 else { return text }
        let tail = (limit - 1) / 2
        return String(text.prefix(limit - 1 - tail)) + "…" + String(text.suffix(tail))
    }

    /// Splits text into lines of at most `width` characters, ending with an ellipsis past `maxLines`.
    static func wrapped(_ text: String, width: Int = 56, maxLines: Int = 4) -> [String] {
        var lines: [String] = []
        var line = ""
        for word in text.split(whereSeparator: \.isWhitespace).map({ truncated(String($0), limit: width) }) {
            if line.isEmpty {
                line = word
            } else if line.count + 1 + word.count <= width {
                line += " " + word
            } else {
                lines.append(line)
                line = word
            }
        }
        if !line.isEmpty { lines.append(line) }
        guard lines.count > maxLines, maxLines > 0 else { return lines }
        lines.removeLast(lines.count - maxLines)
        lines[maxLines - 1] += "…"
        return lines
    }
}

/// Every file action in one place, so menus, rows, and the inspector stay consistent.
struct FindingActions: View {
    @Bindable var model: AppModel
    let finding: FindingSnapshot

    var body: some View {
        if model.canRequeue(finding) {
            Button(model.fileActionTitle(finding)) { model.requeue(id: finding.id) }
        }
        if model.canUndo(finding) {
            Button("Undo Replacement") { model.undo(id: finding.id) }
        }
        if ![.requeueUploading, .requeueSucceeded].contains(finding.disposition) {
            Button("Check Again") { model.recheck(id: finding.id) }
        }
        Divider()
        Button("Reveal in Finder") { Finder.reveal(finding) }
        Button("Copy Diagnostic") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(model.copyDiagnostic(id: finding.id), forType: .string)
        }
        if !finding.hasRepairEvidence && !model.requeueInFlight.contains(finding.id) {
            Divider()
            if finding.disposition != .ignored {
                Button("Ignore This Version") { model.ignore(id: finding.id) }
            }
            if finding.disposition != .resolved {
                Button("Mark as Resolved") { model.markResolved(id: finding.id) }
            }
        }
    }
}

struct LaunchAtLoginToggle: View {
    @Bindable var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(isOn: Binding(get: { model.launchAtLogin }, set: { model.setLaunchAtLogin($0) })) {
                Text("Open at login")
                Text(statusLine)
            }
            .disabled(model.changingLaunchAtLogin)
            .accessibilityHint("Opens Synology Drive Unstuckerator when you log in to this Mac.")
            if model.launchAtLoginNeedsApproval {
                Button("Allow in System Settings…") {
                    SMAppService.openSystemSettingsLoginItems()
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear { model.refreshLaunchAtLoginStatus() }
    }

    private var statusLine: String {
        if model.launchAtLoginNeedsApproval {
            return "macOS needs your approval before this opens at login."
        }
        return model.launchAtLogin ? "Opens when you log in, so folders are watched without starting it yourself."
            : "Stays closed until you open it."
    }
}
