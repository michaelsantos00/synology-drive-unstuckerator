import Darwin
import Foundation
import SQLite3
import Synchronization
import Testing
@testable import DriveMonitorCore

@Suite struct SynologyCatalogTests {
    @Test func readsTasksWithoutTheirTrailingSlash() throws {
        let drive = try SynologyStandIn(); defer { drive.remove() }
        let classic = SynologyCatalog.SyncTask(id: 14, folder: drive.root.appendingPathComponent("Desktop").path, shareName: "Workstation",
                                               remotePath: "/Desktop/", isOnDemand: false)
        try drive.saveTasks([classic, drive.task])
        #expect(try drive.catalog.tasks() == [classic, drive.task])
    }

    @Test func findsAFileByItsPathAndReadsItsDateAsUTC() throws {
        let drive = try SynologyStandIn(); defer { drive.remove() }
        let modified = Date(timeIntervalSince1970: 1_767_032_546)
        try drive.addFile("Client/Spring/Final Cut.mov", "movie", modified: modified)
        let item = try #require(try drive.record("Client/Spring/Final Cut.mov"))
        #expect(item.size == 5 && item.isFile)
        #expect(item.modified == modified)
        #expect(item.hash == SynologyStandIn.hash(Data("movie".utf8)))
        #expect(try drive.record("Client/Spring/final cut.mov") == nil)
        #expect(try drive.record("Client/Spring") != nil)
        #expect(try drive.record("Elsewhere/Final Cut.mov") == nil)
    }

    @Test func findsNamesWrittenInTheOtherUnicodeForm() throws {
        let drive = try SynologyStandIn(); defer { drive.remove() }
        try drive.addFile("Caf\u{e9}.mov", "movie")
        #expect(try drive.record("Cafe\u{301}.mov") != nil)
        #expect(try drive.record("Caf\u{e9}.mov") != nil)
    }

    @Test func listsOtherFilesWithTheSameContents() throws {
        let drive = try SynologyStandIn(); defer { drive.remove() }
        try drive.addFile("v1/Base.mov", "same bytes")
        try drive.addFile("v2/Deep/Base.mov", "same bytes")
        try drive.addFile("v2/Other.mov", "different!")
        try drive.catalog.withItems(of: drive.task) { items in
            let item = try #require(try items.item(at: "v1/Base.mov"))
            #expect(try items.copies(of: item) == ["v2/Deep/Base.mov"])
        }
    }

    /// Synology keeps recent changes in the log beside its database until it merges them.
    @Test func readsChangesSynologyHasNotMergedYetAndLeavesItsFilesAlone() throws {
        let drive = try SynologyStandIn(); defer { drive.remove() }
        let database = drive.data.appendingPathComponent("session/22/db/file.db")
        try drive.addFile("First.mov", "1")
        let files = [database, URL(fileURLWithPath: database.path + "-wal")]
        #expect(try Data(contentsOf: files[1]).isEmpty == false)
        let before = try files.map { (try FileIntegrity.identity($0), try FileIntegrity.sha256($0)) }
        #expect(try drive.record("First.mov")?.size == 1)
        for (file, state) in zip(files, before) {
            #expect(try FileIntegrity.identity(file) == state.0)
            #expect(try FileIntegrity.sha256(file) == state.1)
        }
        // Nothing stays behind in the app's own folder.
        #expect(try FileManager.default.contentsOfDirectory(atPath: drive.support.appendingPathComponent("Reading").path).isEmpty)
    }

    @Test func reportsMissingBusyAndUnreadableRecords() throws {
        let drive = try SynologyStandIn(); defer { drive.remove() }
        let list = drive.data.appendingPathComponent("db/sys.sqlite")
        // SQLite keeps this file while a change to the older kind of database is unfinished.
        try Data().write(to: URL(fileURLWithPath: list.path + "-journal"))
        #expect(throws: SynologyCatalogError.busy) { try drive.catalog.tasks() }
        try FileManager.default.removeItem(atPath: list.path + "-journal")
        try Data("not a database, whatever its name says".utf8).write(to: list)
        #expect(throws: SynologyCatalogError.self) { try drive.catalog.tasks() }
        try FileManager.default.removeItem(at: list)
        #expect(throws: SynologyCatalogError.missing) { try drive.catalog.tasks() }
        // Without permission for the folder, nothing says that they're missing.
        let folder = list.deletingLastPathComponent().path
        chmod(folder, 0)
        defer { chmod(folder, 0o700) }
        #expect(throws: SynologyCatalogError.unreadable("Permission denied")) { try drive.catalog.tasks() }
    }

    /// Synology merges its log into the database again and again. Copies of the two from different moments don't belong together.
    @Test func neverMixesTwoMomentsWhileSynologyKeepsWriting() async throws {
        let drive = try SynologyStandIn(); defer { drive.remove() }
        var handle: OpaquePointer?
        #expect(sqlite3_open(drive.data.appendingPathComponent("session/22/db/file.db").path, &handle) == SQLITE_OK)
        let writer = SynologyWriter(database: try #require(handle))
        // Each row fills a page of its own, so a page that is missing or too old shows up as a wrong sum.
        let parts = (0..<8).map { "part \($0)" }
        for name in parts + ["sum"] {
            writer.run("insert into items (parent, type, name, size, hash) values (0, 'file', '\(name)', 0, '\(String(repeating: "x", count: 3000))')")
        }
        writer.run("pragma wal_autocheckpoint = 1")
        writer.run("pragma synchronous = off")
        let (started, start) = AsyncStream.makeStream(of: Void.self), (stopped, stop) = AsyncStream.makeStream(of: Void.self)
        let isDone = Mutex(false)
        // A thread of its own, because other tests can keep Swift's shared ones busy for longer than all the reads take.
        Thread.detachNewThread {
            var index = 0
            while !isDone.withLock({ $0 }) {
                // Bursts, with pauses in which a reader can succeed.
                let end = ContinuousClock.now + .milliseconds(5)
                repeat {
                    writer.run("update items set size = size + 1 where name in ('\(parts[index % parts.count])', 'sum')")
                    index += 1
                } while ContinuousClock.now < end
                start.finish()
                usleep(15_000)
            }
            stop.finish()
        }
        for await _ in started {}
        let reads = Result {
            let deadline = ContinuousClock.now + .seconds(60)
            var count = 0
            while count < 12 {
                do {
                    let (sum, expected) = try drive.catalog.withItems(of: drive.task) { items in
                        (try parts.reduce(0) { try $0 + (items.item(at: $1)?.size ?? 0) }, try items.item(at: "sum")?.size)
                    }
                    #expect(sum == expected && sum > 0)
                    count += 1
                } catch SynologyCatalogError.busy {
                    // On a busy Mac a read can find no pause in time. It says so instead of guessing.
                    try #require(ContinuousClock.now < deadline, "No read ever succeeded.")
                }
            }
        }
        // Whatever the reads came to, the writer has to end before its files are removed.
        isDone.withLock { $0 = true }
        for await _ in stopped {}
        try reads.get()
    }
}

/// A second connection, as Synology's own process has one.
private final class SynologyWriter: @unchecked Sendable {
    private let database: OpaquePointer

    init(database: OpaquePointer) {
        self.database = database
        sqlite3_busy_timeout(database, 5000)
    }

    deinit { sqlite3_close(database) }

    func run(_ sql: String) {
        let status = sqlite3_exec(database, sql, nil, nil, nil)
        precondition(status == SQLITE_OK, String(cString: sqlite3_errmsg(database)))
    }
}
