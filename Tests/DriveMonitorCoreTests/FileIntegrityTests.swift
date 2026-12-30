import Darwin
import Foundation
import Synchronization
import Testing
@testable import DriveMonitorCore

@Suite struct FileIntegrityTests {
    /// It can also change while macOS is asked who has it open.
    @Test(arguments: ["unchanged", "contents", "date", "replaced", "missing"], [false, true])
    func aFileIsRemovedOnlyWhileItIsTheOneThatWasChecked(_ change: String, whileAsking: Bool) throws {
        let fixture = try RepairFixture(); defer { fixture.remove() }
        let file = fixture.original, checked = try FileIntegrity.identity(file)
        if !whileAsking { try self.change(file, change, in: fixture.root) }
        var questions = 0, after = try? Data(contentsOf: file)
        let removal = try FileIntegrity.remove(file, ifStill: checked) {
            questions += 1
            if whileAsking {
                try self.change(file, change, in: fixture.root)
                after = try? Data(contentsOf: file)
            }
            return false
        }
        #expect(removal == (change == "unchanged" ? .removed : .changed))
        #expect((try? Data(contentsOf: file)) == (change == "unchanged" ? nil : after))
        // The real question fails for a file that isn't there.
        #expect(questions == (whileAsking || change == "unchanged" ? 1 : 0))
    }

    private func change(_ file: URL, _ change: String, in folder: URL) throws {
        switch change {
        case "contents":
            // Same file, size and modification date.
            let date = try FileIntegrity.identity(file).modificationTime
            let handle = try FileHandle(forWritingTo: file)
            try handle.write(contentsOf: Data("newer-contents".utf8))
            try handle.close()
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
        case "date":
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(120)], ofItemAtPath: file.path)
        case "replaced":
            let other = folder.appendingPathComponent("other.mp4")
            try FileManager.default.copyItem(at: file, to: other)
            #expect(rename(other.path, file.path) == 0)
        case "missing":
            try FileManager.default.removeItem(at: file)
        default: break
        }
    }

    @Test(arguments: ["open in an app", "unknown", "refused"]) func aFileStaysThatMayBeInUseOrCannotBeRemoved(_ reason: String) throws {
        let fixture = try RepairFixture(); defer { fixture.remove() }
        let checked = try FileIntegrity.identity(fixture.original)
        if reason == "refused" { #expect(chmod(fixture.root.path, 0o500) == 0) }
        defer { chmod(fixture.root.path, 0o700) }
        let remove = {
            try FileIntegrity.remove(fixture.original, ifStill: checked) {
                if reason == "unknown" { throw MonitoringError.blocked(reason: "No answer") }
                return reason == "open in an app"
            }
        }
        if reason == "unknown" { #expect(throws: MonitoringError.self) { try remove() } } else { #expect(try remove() == .kept) }
        #expect(try FileIntegrity.identity(fixture.original) == checked)
    }

    @Test func aRemovalNeverFollowsAFileThatMovedWhileItWaited() throws {
        let fixture = try RepairFixture(); defer { fixture.remove() }
        let file = fixture.original, moved = fixture.root.appendingPathComponent("moved-by-an-app.mp4")
        let checked = try FileIntegrity.identity(file)
        let started = DispatchSemaphore(value: 0), ended = DispatchSemaphore(value: 0)
        let removed = Mutex<Result<FileIntegrity.Removal, any Error>?>(nil)
        let app = NSFileCoordinator()
        var coordinationError: NSError?, moveError: (any Error)?
        app.coordinate(writingItemAt: file, options: .forMoving, error: &coordinationError) { _ in
            Thread.detachNewThread {
                started.signal()
                let result = Result { try FileIntegrity.remove(file, ifStill: checked) { false } }
                removed.withLock { $0 = result }
                ended.signal()
            }
            started.wait()
            // By now the removal waits for this move, and is told where the file went. If it's late, it only finds no file.
            Thread.sleep(forTimeInterval: 0.2)
            do { try FileManager.default.moveItem(at: file, to: moved) } catch { moveError = error }
            app.item(at: file, didMoveTo: moved)
        }
        #expect(coordinationError == nil && moveError == nil)
        #expect(ended.wait(timeout: .now() + 30) == .success)
        #expect(try removed.withLock { $0 }?.get() == .changed)
        #expect(try String(contentsOf: moved, encoding: .utf8) == "original-bytes")
    }

    /// Restored and repaired files can be many gigabytes.
    @Test(.serialized, arguments: ["compare", "repair", "export"])
    func readingAFileDoesNotKeepItInMemory(_ use: String) async throws {
        let fixture = try RepairFixture(); defer { fixture.remove() }
        let file = fixture.root.appendingPathComponent("large.mov"), size: Int64 = 256 << 20
        #expect(FileManager.default.createFile(atPath: file.path, contents: nil) && truncate(file.path, size) == 0)
        let before = memoryUse()
        switch use {
        case "compare": _ = try FileIntegrity.sha256(file)
        case "repair": _ = try await RequeueEffects.system().hashFile(file)
        default: try await RecoveryExport.copy(source: file, destination: fixture.root.appendingPathComponent("exported.mov"), expectedSHA256: nil)
        }
        // Tests that run at the same time add some tens of megabytes.
        #expect(memoryUse() - before < size * 3 / 4)
    }

    private func memoryUse() -> Int64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? Int64(info.phys_footprint) : 0
    }
}
