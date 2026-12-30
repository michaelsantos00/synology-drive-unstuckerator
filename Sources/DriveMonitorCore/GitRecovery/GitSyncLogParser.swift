import Foundation

struct GitSyncDownload: Equatable, Sendable {
    var path: String
    var session: Int
    var eventID: Int64?

    func sameFile(as other: Self) -> Bool { session == other.session && path == other.path }

    /// Older logs identify a download by its session and path without a server event ID.
    func acknowledges(_ expected: Self) -> Bool {
        sameFile(as: expected) && (expected.eventID == nil || eventID == expected.eventID)
    }
}

public enum GitSyncLogEvent: Equatable, Sendable {
    case permissionFailure(path: String, thread: String?, timestamp: Date?)
    case downloadPath(relativePath: String, thread: String, timestamp: Date?)
    case successful(thread: String, timestamp: Date?)
    case completed(relativePath: String, timestamp: Date?)
}

enum GitSyncLogObservation: Equatable, Sendable {
    case permissionFailure(path: String, worker: String, timestamp: Date)
    case pulled(download: GitSyncDownload?, worker: String)
    case downloadPath(download: GitSyncDownload, worker: String)
    case successful(worker: String, timestamp: Date)
    case completed(download: GitSyncDownload, worker: String, timestamp: Date)
}

public enum GitSyncLogParser {
    public static func parse(_ line: String, calendar: Calendar = .current) -> GitSyncLogEvent? {
        func threadID(_ worker: String) -> String { String(worker.split(separator: ":").last ?? "") }
        switch observation(line, calendar: calendar) {
        case .permissionFailure(let path, let worker, let timestamp):
            return .permissionFailure(path: path, thread: threadID(worker), timestamp: timestamp)
        case .downloadPath(let download, let worker):
            return .downloadPath(relativePath: download.path, thread: threadID(worker), timestamp: parseTimestamp(line, calendar: calendar))
        case .successful(let worker, let timestamp):
            return .successful(thread: threadID(worker), timestamp: timestamp)
        case .completed(let download, _, let timestamp):
            return .completed(relativePath: download.path, timestamp: timestamp)
        case .pulled, nil: return nil
        }
    }

    static func observation(_ line: String, calendar: Calendar) -> GitSyncLogObservation? {
        guard let headerEnd = line.range(of: ") ["),
              let workerStart = line[..<headerEnd.lowerBound].firstIndex(of: "(") else { return nil }
        // Synology pads short process and thread IDs with spaces, as in "( 1021: 3744)".
        let fields = line[line.index(after: workerStart)..<headerEnd.lowerBound].split(separator: ":")
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard fields.count == 2, fields.allSatisfy({ UInt64($0) != nil }) else { return nil }
        let worker = fields.joined(separator: ":")
        let message = line[headerEnd.upperBound...]
        if message.hasPrefix("ERROR] download-remote-handler.cpp("),
           let path = value(in: message, after: "Unable to handle locked/no permission file '", before: "'.", fromEnd: true),
           let timestamp = parseTimestamp(line, calendar: calendar) {
            return .permissionFailure(path: path, worker: worker, timestamp: timestamp)
        }
        if message.hasPrefix("INFO] event-manager.cpp(") {
            if let start = message.range(of: "): PullEvent: Event<") {
                // Any new event releases the previous download association for this worker.
                return .pulled(download: serverDownload(message[start.upperBound...]), worker: worker)
            }
            if let start = message.range(of: "): DoneEvent: Event<"),
               let download = serverDownload(message[start.upperBound...]),
               let timestamp = parseTimestamp(line, calendar: calendar) {
                return .completed(download: download, worker: worker, timestamp: timestamp)
            }
        }
        if message.hasPrefix("INFO] download-remote-handler.cpp("),
           let raw = value(in: message, after: "): Session (", before: "): Path '"), let session = Int(raw),
           let path = value(in: message, after: "): Path '", before: "' is ACL permitted to access, download it") {
            return .downloadPath(download: .init(path: path, session: session), worker: worker)
        }
        if message.hasPrefix("INFO] error-handler.cpp("), message.hasSuffix("Handle error: (0) Successful."),
           let timestamp = parseTimestamp(line, calendar: calendar) {
            return .successful(worker: worker, timestamp: timestamp)
        }
        return nil
    }

    private static func serverDownload(_ event: Substring) -> GitSyncDownload? {
        guard event.hasPrefix("FileAddEvent>[") || event.hasPrefix("FileModifyEvent>["),
              let raw = value(in: event, after: ">[", before: "]{source: server, type: file,"),
              let session = Int(raw),
              let boundary = event.range(of: "', sync_id: ", options: .backwards),
              let pathStart = event[..<boundary.lowerBound].range(of: " path: '"),
              let eventID = Int64(event[boundary.upperBound...].prefix(while: \.isNumber)) else { return nil }
        let path = String(event[pathStart.upperBound..<boundary.lowerBound])
        guard GitSyncFile.kind(for: path) != nil else { return nil }
        return GitSyncDownload(path: path, session: session, eventID: eventID)
    }

    private static func parseTimestamp(_ line: String, calendar: Calendar) -> Date? {
        let text = line.prefix(19)
        let pieces = text.split(separator: "T")
        guard pieces.count == 2 else { return nil }
        let date = pieces[0].split(separator: "-")
        let time = pieces[1].split(separator: ":")
        guard date.count == 3, time.count == 3,
              let year = Int(date[0]), let month = Int(date[1]), let day = Int(date[2]),
              let hour = Int(time[0]), let minute = Int(time[1]), let second = Int(time[2]) else { return nil }
        return calendar.date(from: DateComponents(year: year, month: month, day: day,
                                                  hour: hour, minute: minute, second: second))
    }

    private static func value(in text: Substring, after: String, before: String, fromEnd: Bool = false) -> String? {
        guard let start = text.range(of: after)?.upperBound,
              let end = text[start...].range(of: before, options: fromEnd ? .backwards : [])?.lowerBound else { return nil }
        return String(text[start..<end])
    }
}
