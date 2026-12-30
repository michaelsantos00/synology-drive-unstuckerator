import Darwin
import Foundation
import Testing
@testable import DriveMonitorCore

@Suite struct FileIntegrityTests {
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
