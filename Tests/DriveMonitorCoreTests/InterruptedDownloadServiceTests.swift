import Foundation
import Synchronization
import Testing
@testable import DriveMonitorCore

@Suite(.timeLimit(.minutes(2))) struct InterruptedDownloadServiceTests {
    /// Stands in for macOS and Synology Drive. Time passes only when a test says so, one second at a time.
    private final class Fixture: @unchecked Sendable {
        struct Running {
            var id = UUID()
            var path: String
            var received: Int64 = 0
            /// What it receives each second.
            var speed: Int64
            var file: UInt64
            var isDeleted = false
            var end: ReportedDownload.End?
        }

        let drive: SynologyStandIn
        let folder: String
        private let lock = NSRecursiveLock()
        private var service: InterruptedDownloadService!
        private var events: [ActivityEvent] = []
        private var snapshots: [InterruptedDownloadsSnapshot] = []
        private var nextFile: UInt64 = 1
        private var nextLook = Duration.zero

        var clock = Duration.seconds(1000)
        var sizes: [String: Int64] = [:], inodes: [String: UInt64] = [:]
        /// The files that are on this Mac.
        var here: Set<String> = []
        var running: [Running] = []
        /// Requests macOS hasn't started yet.
        var queued: Set<String> = []
        var requests: [String] = [], stops: [String] = [], listening: Set<String> = []
        var searches = 0, quietChecks = 0
        var isQuiet = true
        /// Something Synology Drive writes that isn't a download.
        var otherFile: SynologyTransfer?
        var hidesRunning = false
        /// Whether a finished download gets to its place although its first name was gone.
        var isMovedAtTheEnd = false
        /// What macOS does with a request. Nil means that nothing happens.
        var onRequest: ((Fixture, String) -> Void)? = { $0.begin($1) }
        /// What someone does while the next download is being stopped.
        var onStop: (() async -> Void)?
        /// Nil while monitoring is paused.
        var watched: [String]?
        var taskIDs: Set<Int64> = [22]

        init() throws {
            drive = try SynologyStandIn()
            folder = drive.folder.path
            watched = [drive.folder.path]
            let system = DownloadSystem(
                transfers: { [unowned self] in
                    lock.withLock {
                        let downloads = running.filter { $0.end == nil && !hidesRunning }
                        return downloads.map { SynologyTransfer(taskIDs: taskIDs, file: $0.file, size: $0.received, isDeleted: $0.isDeleted) } + [otherFile].compactMap(\.self)
                    }
                },
                listen: { [unowned self] folders in lock.withLock { listening = folders } },
                reports: { [unowned self] in lock.withLock { report() } },
                stop: { [unowned self] id in
                    lock.withLock { stop(id) }
                    await lock.withLock { defer { onStop = nil }; return onStop }?()
                },
                request: { [unowned self] path in lock.withLock { requests.append(name(path)); onRequest?(self, name(path)) } },
                isRequested: { [unowned self] path in lock.withLock { queued.contains(name(path)) || running.contains { $0.path == path && $0.end == nil } } },
                isQuiet: { [unowned self] in lock.withLock { quietChecks += 1; return isQuiet } },
                state: { [unowned self] path in lock.withLock { state(path) } },
                folders: { [unowned self] _, _ in lock.withLock { searches += 1; return [folder] } },
                pause: { _ in },
                now: { Date(timeIntervalSince1970: 1_800_000_000) },
                uptime: { [unowned self] in lock.withLock { clock } })
            service = InterruptedDownloadService(catalog: drive.catalog, system: system) { [unowned self] in lock.withLock { watched } }
        }

        func connect() async {
            await service.setHandlers(onSnapshot: { [weak self] snapshot in self?.lock.withLock { self?.snapshots.append(snapshot) } },
                                      onActivity: { [weak self] event in self?.lock.withLock { self?.events.append(event) } })
        }

        private func name(_ path: String) -> String { URL(fileURLWithPath: path).lastPathComponent }
        func path(_ name: String) -> String { folder + "/" + name }

        func add(_ name: String, size: Int64 = 1_000_000_000) {
            sizes[path(name)] = size
            inodes[path(name)] = UInt64(1000 + sizes.count)
        }

        /// Synology Drive starts to download a file.
        func begin(_ name: String, speed: Int64 = 20_000_000, received: Int64 = 0) {
            lock.withLock {
                queued.remove(name)
                running.append(Running(path: path(name), received: received, speed: speed, file: nextFile))
                nextFile += 1
            }
        }

        /// One of Synology Drive's cleanups: every download that is running loses its file.
        func cleanUp() { lock.withLock { for index in running.indices { running[index].isDeleted = true } } }

        func end(_ name: String, _ end: ReportedDownload.End) {
            lock.withLock { for index in running.indices where running[index].path == path(name) && running[index].end == nil { running[index].end = end } }
        }

        private func stop(_ id: UUID) {
            guard let index = running.firstIndex(where: { $0.id == id && $0.end == nil }) else { return }
            stops.append(name(running[index].path))
            running[index].end = .canceled
        }

        private func report() -> [ReportedDownload] {
            guard listening.contains(folder) else { running.removeAll { $0.end != nil }; return [] }
            defer { running.removeAll { $0.end != nil } }
            return running.map { ReportedDownload(id: $0.id, path: $0.path, total: sizes[$0.path] ?? 0, received: $0.received, end: $0.end) }
        }

        private func state(_ path: String) -> LocalFileState? {
            guard let size = sizes[path], let inode = inodes[path], var state = LocalFileState(drive.root.path) else { return nil }
            (state.inode, state.size, state.isRegular, state.isOnlineOnly) = (inode, size, true, !here.contains(path))
            return state
        }

        /// Lets time pass. Downloads go on, and the service looks as often as it wants to.
        func wait(_ seconds: Int) async {
            for _ in 0..<seconds {
                lock.withLock {
                    clock += .seconds(1)
                    for index in running.indices where running[index].end == nil {
                        let size = sizes[running[index].path] ?? 0
                        running[index].received = min(size, running[index].received + running[index].speed)
                        guard running[index].received == size else { continue }
                        // At the end macOS calls it finished either way.
                        running[index].end = .finished
                        if !running[index].isDeleted || isMovedAtTheEnd { here.insert(running[index].path) }
                    }
                }
                guard lock.withLock({ clock >= nextLook }) else { continue }
                let pause = await service.look()
                lock.withLock { nextLook = clock + pause }
            }
        }

        func stopRetrying() async { await service.stopRetrying() }
        var summaries: [String] { lock.withLock { events.map(\.summary) } }
        var kinds: [ActivityKind] { lock.withLock { events.map(\.kind) } }
        var details: [String] { lock.withLock { events.compactMap(\.details) } }
        /// The files being downloaded again, as the menu shows them.
        var shown: [String] { lock.withLock { (snapshots.last?.files ?? []).map { "\($0.filename) \($0.isDownloading ? "downloading" : "waiting")" } } }
    }

    private func make() async throws -> Fixture {
        let fixture = try Fixture()
        await fixture.connect()
        return fixture
    }

    @Test func leavesAWorkingDownloadAlone() async throws {
        let drive = try await make(); defer { drive.drive.remove() }
        drive.add("Reel.mov")
        #expect(drive.listening.isEmpty)
        drive.begin("Reel.mov")
        await drive.wait(10)
        #expect(drive.listening == [drive.folder] && drive.searches == 1)
        await drive.wait(50)
        #expect(drive.here == [drive.path("Reel.mov")] && drive.stops.isEmpty && drive.requests.isEmpty)
        #expect(drive.summaries.isEmpty && drive.shown.isEmpty)
        // Nothing is downloaded anymore, so it stops listening after a minute.
        #expect(drive.listening == [drive.folder])
        await drive.wait(60)
        #expect(drive.listening.isEmpty)
    }

    @Test func downloadsALostFileAgain() async throws {
        let drive = try await make(); defer { drive.drive.remove() }
        drive.add("Reel.mov")
        drive.begin("Reel.mov")
        await drive.wait(12)
        drive.cleanUp()
        await drive.wait(3)
        // Not after the whole gigabyte.
        #expect(drive.stops == ["Reel.mov"] && drive.requests.isEmpty)
        #expect(drive.summaries == ["Synology Drive deleted the download of “Reel.mov” while it was running."])
        #expect(drive.shown == ["Reel.mov waiting"])
        await drive.wait(36)
        #expect(drive.requests.isEmpty)
        await drive.wait(5)
        #expect(drive.requests == ["Reel.mov"] && drive.shown == ["Reel.mov downloading"])
        await drive.wait(60)
        #expect(drive.here == [drive.path("Reel.mov")] && drive.stops == ["Reel.mov"])
        #expect(drive.summaries.last == "Downloaded “Reel.mov”." && drive.kinds == [.requeueStarted, .recovery])
        #expect(drive.details.last == "\(drive.path("Reel.mov"))\nSynology Drive had deleted the download while it was running. Try 2 worked.")
        #expect(drive.shown.isEmpty)
    }

    @Test func waitsForAQuietMomentButNotForever() async throws {
        let drive = try await make(); defer { drive.drive.remove() }
        drive.add("Reel.mov")
        drive.begin("Reel.mov")
        await drive.wait(12)
        drive.cleanUp()
        drive.isQuiet = false
        await drive.wait(200)
        #expect(drive.requests.isEmpty && drive.shown == ["Reel.mov waiting"])
        // Asking takes a moment each time.
        #expect((10...20).contains(drive.quietChecks))
        drive.isQuiet = true
        await drive.wait(12)
        #expect(drive.requests == ["Reel.mov"])
        drive.cleanUp()
        drive.isQuiet = false
        await drive.wait(640)
        #expect(drive.requests.count == 1)
        await drive.wait(40)
        #expect(drive.requests.count == 2)
    }

    @Test func noticesALossInTheLastSecond() async throws {
        let drive = try await make(); defer { drive.drive.remove() }
        drive.add("Reel.mov")
        drive.begin("Reel.mov")
        await drive.wait(49)
        #expect(drive.stops.isEmpty)
        drive.cleanUp()
        await drive.wait(20)
        #expect(drive.here.isEmpty && drive.summaries.isEmpty)
        await drive.wait(5)
        #expect(drive.summaries.count == 1 && drive.shown == ["Reel.mov waiting"])
    }

    @Test func leavesOtherFailuresToMacOS() async throws {
        let drive = try await make(); defer { drive.drive.remove() }
        drive.add("Reel.mov")
        drive.begin("Reel.mov")
        await drive.wait(20)
        // The connection broke, for example. macOS calls that finished, too.
        drive.end("Reel.mov", .finished)
        await drive.wait(60)
        #expect(drive.summaries.isEmpty && drive.requests.isEmpty)
    }

    @Test func respectsACanceledDownload() async throws {
        let drive = try await make(); defer { drive.drive.remove() }
        drive.add("Reel.mov")
        drive.begin("Reel.mov")
        await drive.wait(12)
        drive.end("Reel.mov", .canceled)
        await drive.wait(60)
        #expect(drive.summaries.isEmpty && drive.requests.isEmpty)
        // Also when it's one this started.
        drive.begin("Reel.mov")
        await drive.wait(12)
        drive.cleanUp()
        await drive.wait(50)
        #expect(drive.requests == ["Reel.mov"] && drive.shown == ["Reel.mov downloading"])
        drive.end("Reel.mov", .canceled)
        await drive.wait(120)
        #expect(drive.requests.count == 1 && drive.shown.isEmpty && drive.kinds == [.requeueStarted])
    }

    @Test func givesUpInTheEnd() async throws {
        let drive = try await make(); defer { drive.drive.remove() }
        drive.add("Reel.mov")
        drive.begin("Reel.mov")
        drive.onRequest = { $0.begin($1); $0.cleanUp() }
        await drive.wait(12)
        drive.cleanUp()
        await drive.wait(3000)
        #expect(drive.requests.count == 9 && drive.stops.count == 10 && drive.running.isEmpty)
        #expect(drive.kinds == [.requeueStarted, .requeueFailed] && drive.summaries.last == "“Reel.mov” couldn’t be downloaded.")
        #expect(drive.shown.isEmpty)
        // The next one someone starts gets the same help.
        drive.onRequest = { $0.begin($1) }
        drive.begin("Reel.mov")
        await drive.wait(12)
        drive.cleanUp()
        await drive.wait(110)
        #expect(drive.here == [drive.path("Reel.mov")] && drive.kinds.suffix(2) == [.requeueStarted, .recovery])
    }

    @Test func waitsForItsTurnInMacOSQueue() async throws {
        let drive = try await make(); defer { drive.drive.remove() }
        drive.add("Reel.mov")
        drive.begin("Reel.mov")
        await drive.wait(12)
        drive.cleanUp()
        drive.onRequest = { $0.queued.insert($1) }
        await drive.wait(1000)
        #expect(drive.requests.count == 1 && drive.shown == ["Reel.mov downloading"])
        drive.begin("Reel.mov")
        await drive.wait(60)
        #expect(drive.here == [drive.path("Reel.mov")] && drive.kinds == [.requeueStarted, .recovery])
    }

    @Test func asksAgainWhenARequestGetsLost() async throws {
        let drive = try await make(); defer { drive.drive.remove() }
        drive.add("Reel.mov")
        drive.begin("Reel.mov")
        await drive.wait(12)
        drive.cleanUp()
        drive.onRequest = nil
        await drive.wait(70)
        #expect(drive.requests.count == 1 && drive.shown == ["Reel.mov waiting"])
        await drive.wait(65)
        #expect(drive.requests.count == 2)
        // A try that ends at once counts as a failed one, too.
        drive.onRequest = { $0.begin($1); $0.end($1, .finished) }
        await drive.wait(150)
        #expect(drive.requests.count == 3)
        drive.onRequest = { $0.begin($1) }
        await drive.wait(400)
        #expect(drive.here == [drive.path("Reel.mov")] && drive.details.last?.hasSuffix("Try 5 worked.") == true)
    }

    @Test func stopsOnlyTheDownloadThatIsLost() async throws {
        let drive = try await make(); defer { drive.drive.remove() }
        for name in ["A.mov", "B.mov", "C.mov"] { drive.add(name, size: 2_000_000_000) }
        drive.begin("A.mov")
        drive.begin("B.mov", speed: 21_000_000)
        await drive.wait(12)
        drive.cleanUp()
        // This one starts right after the cleanup, so it keeps its file.
        drive.begin("C.mov")
        await drive.wait(5)
        #expect(Set(drive.stops) == ["A.mov", "B.mov"] && drive.shown == ["A.mov waiting", "B.mov waiting"])
        #expect(drive.running.map(\.path) == [drive.path("C.mov")])
        await drive.wait(160)
        #expect(drive.here.count == 3 && drive.stops.count == 2 && drive.shown.isEmpty)
    }

    @Test func tellsTwoDownloadsApartFromTheStart() async throws {
        let drive = try await make(); defer { drive.drive.remove() }
        drive.add("A.mov", size: 2_000_000_000)
        drive.add("B.mov", size: 2_000_000_000)
        drive.begin("A.mov")
        // The cleanup comes before this knows of either, and the second download starts right after it.
        await drive.wait(3)
        drive.cleanUp()
        drive.begin("B.mov")
        await drive.wait(7)
        #expect(drive.stops == ["A.mov"] && drive.shown == ["A.mov waiting"])
        await drive.wait(200)
        #expect(drive.here.count == 2 && drive.stops.count == 1)
    }

    @Test func aDeletedFileThatOnlyLooksLikeTheDownloadDoesntStopIt() async throws {
        let drive = try await make(); defer { drive.drive.remove() }
        drive.add("Reel.mov")
        drive.begin("Reel.mov", speed: 21_000_000)
        drive.hidesRunning = true
        // Synology Drive is writing something else that has no name, and for a moment it's about as large.
        drive.otherFile = SynologyTransfer(taskIDs: [22], file: 99, size: 112_000_000, isDeleted: true)
        await drive.wait(70)
        #expect(drive.here == [drive.path("Reel.mov")] && drive.stops.isEmpty && drive.summaries.isEmpty)
    }

    /// Repeated, because which one is looked at first is up to chance.
    @Test(arguments: 1...12) func waitsUntilTwoDownloadsCanBeToldApart(_ run: Int) async throws {
        let drive = try await make(); defer { drive.drive.remove() }
        drive.add("A.mov", size: 2_000_000_000)
        drive.add("B.mov", size: 2_000_000_000)
        drive.begin("A.mov")
        await drive.wait(3)
        drive.cleanUp()
        // Two seconds later, when this hears of both, they're exactly as far as each other, and they drift apart only slowly.
        drive.begin("B.mov", speed: 20_500_000, received: 59_000_000)
        await drive.wait(10)
        #expect(drive.stops == ["A.mov"])
    }

    @Test func aFileThatIsGoneOnlyAtTheVeryEndIsNotLost() async throws {
        let drive = try await make(); defer { drive.drive.remove() }
        drive.add("Reel.mov")
        drive.begin("Reel.mov")
        await drive.wait(48)
        // For a moment its old name is gone because it's being moved to its place.
        drive.cleanUp()
        drive.isMovedAtTheEnd = true
        await drive.wait(60)
        #expect(drive.here == [drive.path("Reel.mov")] && drive.stops.isEmpty && drive.summaries.isEmpty)
    }

    @Test func ignoresWhatItDoesntWatch() async throws {
        let drive = try await make(); defer { drive.drive.remove() }
        drive.add("Reel.mov")
        // Another synced folder is busy.
        drive.taskIDs = [7]
        drive.begin("Reel.mov")
        await drive.wait(20)
        #expect(drive.searches == 0 && drive.listening.isEmpty)
        drive.end("Reel.mov", .finished)
        await drive.wait(60)
        drive.taskIDs = [22]
        // Small files, and the copies a restore checks.
        drive.add("Note.txt", size: 49_000_000)
        drive.add("Reel.__requeued-20270101-120000.mov")
        drive.begin("Note.txt", speed: 1_000_000)
        drive.begin("Reel.__requeued-20270101-120000.mov")
        await drive.wait(15)
        #expect(drive.listening == [drive.folder])
        drive.cleanUp()
        await drive.wait(120)
        #expect(drive.stops.isEmpty && drive.requests.isEmpty && drive.summaries.isEmpty)
    }

    @Test func searchesOnceForADownloadItCantFind() async throws {
        let drive = try await make(); defer { drive.drive.remove() }
        drive.add("Note.txt", size: 40_000_000_000)
        drive.sizes[drive.path("Note.txt")] = nil
        drive.running = [.init(path: drive.path("Note.txt"), speed: 0, file: 5)]
        drive.sizes[drive.path("Note.txt")] = 1
        await drive.wait(300)
        #expect(drive.searches == 1)
        drive.running = [.init(path: drive.path("Note.txt"), speed: 0, file: 6)]
        await drive.wait(300)
        #expect(drive.searches == 2)
    }

    @Test func forgetsEverythingWhilePaused() async throws {
        let drive = try await make(); defer { drive.drive.remove() }
        drive.add("Reel.mov")
        drive.begin("Reel.mov")
        await drive.wait(12)
        drive.cleanUp()
        await drive.wait(3)
        #expect(drive.shown == ["Reel.mov waiting"])
        drive.watched = nil
        await drive.wait(3)
        #expect(drive.shown.isEmpty && drive.listening.isEmpty)
        drive.watched = [drive.folder]
        await drive.wait(120)
        #expect(drive.requests.isEmpty)
    }

    @Test func forgetsFilesInAFolderThatIsNoLongerWatched() async throws {
        let drive = try await make(); defer { drive.drive.remove() }
        drive.add("Reel.mov")
        drive.begin("Reel.mov")
        await drive.wait(12)
        drive.cleanUp()
        await drive.wait(3)
        drive.watched = [drive.folder + "/Other"]
        await drive.wait(120)
        #expect(drive.requests.isEmpty && drive.shown.isEmpty && drive.kinds == [.requeueStarted])
    }

    @Test(arguments: ["deleted", "replaced", "copied here"]) func stopsWhenTheFileIsAnother(_ change: String) async throws {
        let drive = try await make(); defer { drive.drive.remove() }
        drive.add("Reel.mov")
        drive.begin("Reel.mov")
        await drive.wait(12)
        drive.cleanUp()
        await drive.wait(10)
        switch change {
        case "deleted": drive.sizes[drive.path("Reel.mov")] = nil
        case "replaced": drive.inodes[drive.path("Reel.mov")] = 1
        default: drive.here = [drive.path("Reel.mov")]
        }
        await drive.wait(120)
        #expect(drive.requests.isEmpty && drive.shown.isEmpty)
        #expect(drive.kinds == (change == "copied here" ? [.requeueStarted, .recovery] : [.requeueStarted]))
    }

    @Test func canBeCalledOff() async throws {
        let drive = try await make(); defer { drive.drive.remove() }
        for name in ["A.mov", "B.mov", "C.mov"] { drive.add(name, size: 4_000_000_000) }
        drive.begin("A.mov")
        drive.begin("B.mov", speed: 30_000_000)
        await drive.wait(12)
        drive.cleanUp()
        drive.onRequest = { fixture, name in if name == "A.mov" { fixture.begin(name) } else { fixture.queued.insert(name) } }
        await drive.wait(50)
        drive.begin("C.mov", speed: 40_000_000)
        await drive.wait(5)
        #expect(drive.shown == ["A.mov downloading", "B.mov downloading"])
        drive.stops = []
        await drive.stopRetrying()
        // The one nobody had to rescue goes on.
        #expect(drive.stops == ["A.mov"] && drive.shown.isEmpty)
        await drive.wait(110)
        #expect(drive.here == [drive.path("C.mov")] && drive.requests.count == 2)
    }

    @Test func staysCalledOffWhenMoreIsLostInThatMoment() async throws {
        let drive = try await make(); defer { drive.drive.remove() }
        for name in ["A.mov", "B.mov"] { drive.add(name, size: 4_000_000_000) }
        drive.begin("A.mov")
        drive.begin("B.mov", speed: 30_000_000)
        await drive.wait(12)
        drive.cleanUp()
        await drive.wait(55)
        #expect(drive.shown == ["A.mov downloading", "B.mov downloading"])
        drive.cleanUp()
        drive.onStop = { [unowned drive] in await drive.stopRetrying() }
        await drive.wait(200)
        #expect(drive.requests.count == 2 && drive.running.isEmpty && drive.shown.isEmpty)
    }

    @Test func recognizesAProcessThatBeginsAsAHelper() {
        let provider = "/Applications/Example.app/Contents/PlugIns/SynologyDriveFileProvider.appex/Contents/MacOS/SynologyDriveFileProvider"
        var processes = SynologyTransferProbe.Processes(), asked: [pid_t] = []
        // For the third one macOS has no answer yet.
        var paths: [pid_t: String] = [1: "/usr/libexec/other", 2: "/usr/libexec/xpcproxy", 3: ""]
        func look() -> Set<pid_t> {
            processes.providers(among: Set(paths.keys)) { id in
                asked.append(id)
                return paths[id].flatMap { $0.isEmpty ? nil : $0 }
            }
        }
        #expect(look().isEmpty && look().isEmpty)
        paths[2] = provider
        #expect(look() == [2])
        paths[3] = provider
        #expect(look() == [2, 3])
        // From then on they're known, and the other one isn't asked forever.
        for _ in 0..<100 { #expect(look() == [2, 3]) }
        #expect(asked.filter { $0 == 2 }.count == 3 && asked.filter { $0 == 3 }.count == 4 && asked.filter { $0 == 1 }.count == 20)
        // Later the same IDs can belong to other processes.
        (paths[1], paths[2]) = (nil, nil)
        #expect(look() == [3])
        (paths[1], paths[2]) = (provider, "/usr/libexec/other")
        #expect(look() == [1, 3])
    }

    @Test func tellsSynologysDownloadsFromItsRecords() {
        let home = "/Users/example/Library"
        let files: [SynologyTransferProbe.OpenFile] = [
            .init(path: "\(home)/Application Support/SynologyDrive/log/file-provider-lib.log", inode: 1, size: 10, links: 1, isWritable: true),
            .init(path: "\(home)/Application Support/SynologyDrive/data/session/22/db/file.db", inode: 2, size: 20, links: 1, isWritable: true),
            .init(path: "\(home)/Application Support/SynologyDrive/data/session/22/db/file.db-wal", inode: 3, size: 30, links: 1, isWritable: true),
            .init(path: "/System/Library/Fonts/Font.ttc", inode: 4, size: 40, links: 1, isWritable: false),
            .init(path: "\(home)/Containers/com.synology.CloudStationUI.FileProvider/Data/tmp/A", inode: 5, size: 50, links: 1, isWritable: true),
            .init(path: "\(home)/Containers/com.synology.CloudStationUI.FileProvider/Data/tmp/B", inode: 6, size: 60, links: 0, isWritable: true)
        ]
        #expect(SynologyTransferProbe.transfers(in: files) == [
            SynologyTransfer(taskIDs: [22], file: 5, size: 50, isDeleted: false), SynologyTransfer(taskIDs: [22], file: 6, size: 60, isDeleted: true)
        ])
        #expect(SynologyTransferProbe.transfers(in: []).isEmpty)
    }

    /// The same question about this process, because no process of Synology Drive's runs during tests.
    @Test func seesAnOpenFileThatWasDeleted() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("download-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close(); try? FileManager.default.removeItem(at: url) }
        try file.write(contentsOf: Data(count: 4096))
        let inode = try #require(LocalFileState(url.path)?.inode)
        let before = try #require(SynologyTransferProbe.openFiles(of: getpid()).first { $0.inode == inode })
        #expect(before.size == 4096 && before.links == 1 && before.isWritable && before.path.hasSuffix(url.lastPathComponent))
        try FileManager.default.removeItem(at: url)
        try file.write(contentsOf: Data(count: 4096))
        let after = try #require(SynologyTransferProbe.openFiles(of: getpid()).first { $0.inode == inode })
        #expect(after.size == 8192 && after.links == 0)
        #expect(SynologyTransferProbe.openFiles(of: -1).isEmpty)
    }

    @Test func readsSynologysBackgroundTasksFromTheLog() {
        func answer(_ output: String, exit code: Int32 = 0) -> Bool {
            SynologyBackgroundTasks.interpret(CommandResult(exitCode: code, standardOutput: output, standardError: ""))
        }
        let header = "Timestamp               Ty Process[PID:TID]\n"
        #expect(answer(header))
        #expect(!answer(header + "2027-01-01 15:50:24.177 Db SynologyDriveFileProvider[1:2] [com.synology.CloudStationUI.FileProvider:Provider] Init FileProviderExtension successfully with taskId: 6\n"))
        #expect(!answer(header + "2027-01-01 15:50:32.880 Db SynologyDriveFileProvider[1:2] [com.synology.CloudStationUI.FileProvider:Provider] FileProviderExtension: invalidate() with taskId: 6\n"))
        // Without permission to read the log there is no answer.
        #expect(answer("log: Could not open local log store", exit: 64) && SynologyBackgroundTasks.interpret(nil))
    }

    @Test func findsNoOnlineOnlyFilesWhereThereAreNone() throws {
        let drive = try SynologyStandIn(); defer { drive.remove() }
        try drive.addFile("Project/Reel.mov", "footage")
        #expect(try OnlineOnlySearch.folders(in: drive.folder.path, withFilesOf: 1).isEmpty)
        #expect(throws: POSIXError.self) { try OnlineOnlySearch.folders(in: drive.folder.path + "/Missing", withFilesOf: 1) }
    }
}
