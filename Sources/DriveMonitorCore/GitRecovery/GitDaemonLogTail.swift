import Darwin
import Foundation

/// Incremental reader for Synology Drive's `daemon.log`. It drains the open file to EOF before
/// reading its observed replacement, with an 8 MiB read limit across both files per poll.
public final class GitDaemonLogTail: @unchecked Sendable {
    public enum Start: Equatable, Sendable {
        case end
        case recent(bytes: Int)
    }

    private let url: URL
    private let lock = NSLock()
    private var start: Start
    private var current: LogFile?
    private var replacement: LogFile?

    public init(url: URL, start: Start = .end) {
        self.url = url
        self.start = start
    }

    /// Reads complete lines currently available. A trailing partial line stays buffered.
    public func readNewLines() -> [String] {
        lock.withLock {
            guard var file = current ?? LogFile(url: url, start: start) else { return [] }
            current = file
            var lines: [String] = []
            var remaining = 8 * 1024 * 1024
            var chunk = [UInt8](repeating: 0, count: 256 * 1024)
            // Visit at most two files even if empty logs keep rotating. Pin each observed
            // successor before draining its predecessor, which can take multiple polls.
            for _ in 0..<2 {
                if replacement == nil { replacement = file.replacement(at: url) }
                guard file.readToEOF(into: &lines, remaining: &remaining, chunk: &chunk),
                      let next = replacement else { break }
                current = next
                file = next
                replacement = nil
            }
            return lines
        }
    }

    /// Used when the user turns the feature on, so an already-active retry loop is picked up.
    public func seekToRecent(bytes: Int = 256 * 1024) {
        reset(to: .recent(bytes: bytes))
    }

    public func seekToEnd() {
        reset(to: .end)
    }

    private func reset(to start: Start) {
        lock.withLock {
            current = nil
            replacement = nil
            self.start = start
        }
    }

    private final class LogFile {
        private static let maxLineBytes = 64 * 1024
        private static let checkpointBytes = 64
        private let descriptor: Int32
        private let identity: (dev_t, ino_t)
        private var offset: off_t
        private var checkpoint: [UInt8] = []
        private var partialLine: [UInt8] = []
        private var discardingLine = false

        init?(url: URL, start: Start? = nil) {
            let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            guard descriptor >= 0 else { return nil }
            var info = stat()
            guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
                close(descriptor)
                return nil
            }
            self.descriptor = descriptor
            identity = (info.st_dev, info.st_ino)
            switch start {
            case .end:
                offset = info.st_size
            case .recent(let bytes):
                offset = max(0, info.st_size - off_t(max(0, bytes)))
            case nil:
                offset = 0
            }
        }

        deinit { close(descriptor) }

        func replacement(at url: URL) -> LogFile? {
            var info = stat()
            guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
                  (info.st_dev, info.st_ino) != identity,
                  let file = LogFile(url: url), file.identity != identity else { return nil }
            return file
        }

        /// Only a successful read at EOF permits retiring this descriptor.
        func readToEOF(into lines: inout [String], remaining: inout Int, chunk: inout [UInt8]) -> Bool {
            guard checkPosition(remaining: &remaining, chunk: &chunk) else { return false }
            while remaining > 0 {
                let count = read(at: offset, limit: min(remaining, chunk.count), into: &chunk)
                guard count > 0 else { return count == 0 }
                remaining -= count
                offset += off_t(count)
                let bytes = chunk.prefix(count)
                let suffix = bytes.suffix(Self.checkpointBytes)
                checkpoint.removeFirst(max(0, checkpoint.count + suffix.count - Self.checkpointBytes))
                checkpoint.append(contentsOf: suffix)
                consume(bytes, into: &lines)
            }
            return false
        }

        private func checkPosition(remaining: inout Int, chunk: inout [UInt8]) -> Bool {
            guard offset > 0 else { return true }
            // Compare bytes immediately before the cursor on the open descriptor. A truncate
            // followed by rapid regrowth can change these bytes while leaving the size larger.
            let length = min(Int(offset), Self.checkpointBytes)
            guard remaining >= length else { return false }
            let count = read(at: offset - off_t(length), limit: length, into: &chunk)
            guard count >= 0 else { return false }
            remaining -= count
            let bytes = chunk.prefix(count)
            if count < length || (!checkpoint.isEmpty && !checkpoint.elementsEqual(bytes)) {
                offset = 0
                checkpoint.removeAll(keepingCapacity: true)
                partialLine.removeAll(keepingCapacity: true)
                discardingLine = false
            } else if checkpoint.isEmpty {
                // An initial seek may land exactly at the beginning of a complete line.
                checkpoint.append(contentsOf: bytes)
                discardingLine = bytes.last != 0x0a
            }
            return true
        }

        private func read(at position: off_t, limit: Int, into chunk: inout [UInt8]) -> Int {
            chunk.withUnsafeMutableBytes { raw in
                var count: Int
                repeat {
                    count = Darwin.pread(descriptor, raw.baseAddress, limit, position)
                } while count < 0 && errno == EINTR
                return count
            }
        }

        private func consume(_ bytes: ArraySlice<UInt8>, into lines: inout [String]) {
            var rest = bytes
            while !rest.isEmpty {
                let newline = rest.firstIndex(of: 0x0a)
                let part = rest[..<(newline ?? rest.endIndex)]
                if !discardingLine {
                    // Allow a trailing CR while waiting for the LF of a CRLF delimiter.
                    if part.count > Self.maxLineBytes + 1 - partialLine.count {
                        discardingLine = true
                        partialLine.removeAll(keepingCapacity: true)
                    } else {
                        partialLine.append(contentsOf: part)
                    }
                }
                guard let newline else { return }
                if partialLine.last == 0x0d { partialLine.removeLast() }
                if !discardingLine, partialLine.count <= Self.maxLineBytes,
                   let text = String(bytes: partialLine, encoding: .utf8) {
                    lines.append(text)
                }
                partialLine.removeAll(keepingCapacity: true)
                discardingLine = false
                rest = rest[rest.index(after: newline)...]
            }
        }
    }
}
