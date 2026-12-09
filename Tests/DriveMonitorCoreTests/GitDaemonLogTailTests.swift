import Foundation
import Testing
@testable import DriveMonitorCore

private func withLog(_ initial: String = "", _ test: (URL, FileHandle) throws -> Void) throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let log = directory.appendingPathComponent("daemon.log")
    try Data(initial.utf8).write(to: log)
    let writer = try FileHandle(forWritingTo: log)
    defer { try? writer.close() }
    try writer.seekToEnd()
    try test(log, writer)
}

private let recordSize = 32 * 1024
private let recordsPerPoll = 8 * 1024 * 1024 / recordSize

private func paddingRecords(_ count: Int) -> Data {
    var data = Data(repeating: 0x78, count: count * recordSize)
    for newline in stride(from: recordSize - 1, to: data.count, by: recordSize) {
        data[newline] = 0x0a
    }
    return data
}

@Suite struct GitDaemonLogTailTests {
    @Test func drainsRenamedWriterThroughAPathGapAndSeparatesPartialLines() throws {
        try withLog("history\n") { log, writer in
            let tail = GitDaemonLogTail(url: log)
            #expect(tail.readNewLines().isEmpty)
            try writer.write(contentsOf: Data("old ".utf8))
            #expect(tail.readNewLines().isEmpty)
            try FileManager.default.moveItem(at: log, to: log.appendingPathExtension("1"))
            try writer.write(contentsOf: Data("completion\nlast ".utf8))
            #expect(tail.readNewLines() == ["old completion"])

            try Data("new first\nnew ".utf8).write(to: log)
            try writer.write(contentsOf: Data("completion\nold fragment".utf8))
            #expect(tail.readNewLines() == ["last completion", "new first"])
            let newWriter = try FileHandle(forWritingTo: log)
            defer { try? newWriter.close() }
            try newWriter.seekToEnd()
            try newWriter.write(contentsOf: Data("second\n".utf8))
            #expect(tail.readNewLines() == ["new second"])
            #expect(tail.readNewLines().isEmpty)
        }
    }

    @Test func aRotatedBacklogSpansPollsAndKeepsTheObservedReplacement() throws {
        try withLog { log, writer in
            let tail = GitDaemonLogTail(url: log)
            #expect(tail.readNewLines().isEmpty)
            try FileManager.default.moveItem(at: log, to: log.appendingPathExtension("1"))
            try writer.write(contentsOf: Data("old start\n".utf8))
            try writer.write(contentsOf: paddingRecords(recordsPerPoll))
            try writer.write(contentsOf: Data("old end\n".utf8))
            try Data("middle\n".utf8).write(to: log)

            let first = tail.readNewLines()
            #expect(first.first == "old start")
            #expect(first.count == recordsPerPoll)
            #expect(first.dropFirst().allSatisfy { $0.utf8.count == recordSize - 1 })

            try FileManager.default.moveItem(at: log, to: log.appendingPathExtension("2"))
            try Data("third\n".utf8).write(to: log)
            let second = tail.readNewLines()
            try FileManager.default.moveItem(at: log, to: log.appendingPathExtension("3"))
            try Data("newest\n".utf8).write(to: log)
            let rest = second + tail.readNewLines() + tail.readNewLines()
            #expect(rest.first?.utf8.count == recordSize - 1)
            #expect(rest.dropFirst() == ["old end", "middle", "third", "newest"])
            #expect(tail.readNewLines().isEmpty)
        }
    }

    @Test func rotationSharesTheEightMiBReadBudget() throws {
        try withLog { log, writer in
            let tail = GitDaemonLogTail(url: log)
            #expect(tail.readNewLines().isEmpty)
            try FileManager.default.moveItem(at: log, to: log.appendingPathExtension("1"))
            // The last padding newline in the replacement is one byte beyond this poll's budget.
            try writer.write(contentsOf: Data([0x0a]))
            try (paddingRecords(recordsPerPoll) + Data("end\n".utf8)).write(to: log)

            let first = tail.readNewLines()
            #expect(first.count == recordsPerPoll)
            #expect(first.first == "")
            #expect(first.dropFirst().allSatisfy { $0.utf8.count == recordSize - 1 })
            let second = tail.readNewLines()
            #expect(second.count == 2)
            #expect(second.first?.utf8.count == recordSize - 1)
            #expect(second.last == "end")
            #expect(tail.readNewLines().isEmpty)
        }
    }

    @Test func includesANewlineOnTheLastByteOfAPoll() throws {
        try withLog { log, writer in
            let tail = GitDaemonLogTail(url: log)
            #expect(tail.readNewLines().isEmpty)
            try writer.write(contentsOf: paddingRecords(recordsPerPoll) + Data([0x0a]))
            let first = tail.readNewLines()
            #expect(first.count == recordsPerPoll)
            #expect(first.allSatisfy { $0.utf8.count == recordSize - 1 })
            #expect(tail.readNewLines() == [""])
            #expect(tail.readNewLines().isEmpty)
        }
    }

    @Test func recentAndEndStartOnCompleteLineBoundaries() throws {
        try withLog("skip\nfirst\nlast\n") { log, writer in
            let tail = GitDaemonLogTail(url: log, start: .recent(bytes: "first\nlast\n".utf8.count))
            #expect(tail.readNewLines() == ["first", "last"])
            tail.seekToRecent(bytes: "irst\nlast\n".utf8.count)
            #expect(tail.readNewLines() == ["last"])
            tail.seekToRecent(bytes: 0)
            #expect(tail.readNewLines().isEmpty)
            try writer.write(contentsOf: Data("at boundary\npartial".utf8))
            #expect(tail.readNewLines() == ["at boundary"])

            tail.seekToEnd()
            #expect(tail.readNewLines().isEmpty)
            try writer.write(contentsOf: Data(" suffix\nwhole\n".utf8))
            #expect(tail.readNewLines() == ["whole"])
        }
    }

    @Test func truncationClearsAnUnfinishedLineOnTheRenamedDescriptor() throws {
        try withLog("old\nunfinished line") { log, writer in
            let tail = GitDaemonLogTail(url: log, start: .recent(bytes: 1024))
            #expect(tail.readNewLines() == ["old"])
            try FileManager.default.moveItem(at: log, to: log.appendingPathExtension("1"))
            try Data("new\n".utf8).write(to: log)
            try writer.truncate(atOffset: 0)
            try writer.seek(toOffset: 0)
            try writer.write(contentsOf: Data("rebuilt\n".utf8))
            #expect(tail.readNewLines() == ["rebuilt", "new"])
        }
    }

    @Test func truncationWhileSkippingAPartialLineKeepsTheFirstNewRecord() throws {
        try withLog("historical unterminated line") { log, writer in
            let tail = GitDaemonLogTail(url: log, start: .recent(bytes: 4))
            #expect(tail.readNewLines().isEmpty)
            try writer.truncate(atOffset: 0)
            try writer.seek(toOffset: 0)
            try writer.write(contentsOf: Data("first\n".utf8))
            #expect(tail.readNewLines() == ["first"])
        }
    }

    @Test func detectsARewrittenLogThatHasAlreadyRegrownPastTheOffset() throws {
        try withLog("old\npartial") { log, writer in
            let tail = GitDaemonLogTail(url: log, start: .recent(bytes: 1024))
            #expect(tail.readNewLines() == ["old"])
            try writer.truncate(atOffset: 0)
            try writer.seek(toOffset: 0)
            try writer.write(contentsOf: Data("replacement\nnext\n".utf8))
            #expect(tail.readNewLines() == ["replacement", "next"])
            #expect(tail.readNewLines().isEmpty)
        }
    }

    @Test func discardsAnOversizedLineThroughItsNewlineAndAcceptsTheExactLimit() throws {
        try withLog { log, writer in
            let tail = GitDaemonLogTail(url: log)
            #expect(tail.readNewLines().isEmpty)
            let limit = 64 * 1024
            try writer.write(contentsOf: Data(repeating: 0x61, count: limit))
            #expect(tail.readNewLines().isEmpty)
            try writer.write(contentsOf: Data([0x0a]) + Data(repeating: 0x62, count: limit + 1))
            #expect(tail.readNewLines().map { $0.utf8.count } == [limit])
            try writer.write(contentsOf: Data("misleading suffix\nvalid\n".utf8))
            #expect(tail.readNewLines() == ["valid"])
            try writer.write(contentsOf: Data(repeating: 0x62, count: limit + 1) + Data("\nnext\n".utf8))
            #expect(tail.readNewLines() == ["next"])
        }
    }

    @Test func decodesOnlyCompleteUTF8LinesAcrossPolls() throws {
        try withLog { log, writer in
            let tail = GitDaemonLogTail(url: log)
            #expect(tail.readNewLines().isEmpty)
            try writer.write(contentsOf: Data([0xf0, 0x9f]))
            #expect(tail.readNewLines().isEmpty)
            try writer.write(contentsOf: Data([0x8d, 0x8f, 0x0a, 0x0a, 0xff, 0x0a]))
            #expect(tail.readNewLines() == ["🍏", ""])
            #expect(tail.readNewLines().isEmpty)
        }
    }

    @Test func handlesSplitCRLFAtTheLineSizeLimit() throws {
        try withLog { log, writer in
            let tail = GitDaemonLogTail(url: log)
            #expect(tail.readNewLines().isEmpty)
            let limit = 64 * 1024
            try writer.write(contentsOf: Data("first\r\nembedded\rreturn\r".utf8))
            #expect(tail.readNewLines() == ["first"])
            try writer.write(contentsOf: Data([0x0a]) + Data(repeating: 0x61, count: limit) + Data([0x0d]))
            #expect(tail.readNewLines() == ["embedded\rreturn"])
            try writer.write(contentsOf: Data([0x0a, 0x0d, 0x0a]))
            #expect(tail.readNewLines().map { $0.utf8.count } == [limit, 0])
        }
    }
}
