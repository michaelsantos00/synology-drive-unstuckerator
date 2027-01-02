import Darwin
import Foundation
import Synchronization

/// A file that one of Synology Drive's File Provider processes is writing outside its own records, which is how it downloads.
struct SynologyTransfer: Equatable, Sendable {
    /// The synced folders this process works for.
    var taskIDs: Set<Int64>
    var file: UInt64
    var size: Int64
    /// The file has no name anymore. Synology Drive only notices at the end, when it wants to move the file to its place.
    var isDeleted: Bool
}

/// Sees what Synology Drive is downloading by the files its File Provider processes have open. macOS tells that about the user's
/// own processes without any permission. The files themselves are never opened, and nothing is sent to those processes.
final class SynologyTransferProbe: Sendable {
    struct OpenFile: Equatable, Sendable {
        var path: String
        var inode: UInt64
        var size: Int64
        var links: UInt16
        var isWritable: Bool
    }

    /// Which processes are Synology Drive's File Providers. Asking a process for its path is most of the work, so this remembers the
    /// answers.
    struct Processes: Sendable {
        private static let executable = "/SynologyDriveFileProvider.appex/Contents/MacOS/SynologyDriveFileProvider"
        private var providers: Set<pid_t> = []
        /// How often each of the others was asked.
        private var others: [pid_t: Int] = [:]

        /// A process can begin as a helper of macOS that becomes the real one under the same ID. That takes milliseconds, or longer
        /// on a busy Mac, so a new process is asked at several looks before its answer counts.
        mutating func providers(among running: Set<pid_t>, path: (pid_t) -> String?) -> Set<pid_t> {
            providers.formIntersection(running)
            others = others.filter { running.contains($0.key) }
            for id in running where !providers.contains(id) && others[id, default: 0] < 20 {
                if path(id)?.hasSuffix(Self.executable) == true { providers.insert(id) } else { others[id, default: 0] += 1 }
            }
            return providers
        }
    }

    private let processes = Mutex(Processes())

    func transfers() -> [SynologyTransfer] {
        var ids = [pid_t](repeating: 0, count: 8192)
        let size = proc_listpids(UInt32(PROC_UID_ONLY), getuid(), &ids, Int32(ids.count * MemoryLayout<pid_t>.stride))
        let running = Set(ids.prefix(max(0, Int(size)) / MemoryLayout<pid_t>.stride))
        return processes.withLock { $0.providers(among: running, path: Self.path(of:)) }.flatMap { Self.transfers(in: Self.openFiles(of: $0)) }
    }

    private static func path(of process: pid_t) -> String? {
        withUnsafeTemporaryAllocation(of: CChar.self, capacity: 4 * Int(MAXPATHLEN)) { buffer in
            proc_pidpath(process, buffer.baseAddress!, UInt32(buffer.count)) > 0 ? String(cString: buffer.baseAddress!) : nil
        }
    }

    /// The regular files a process has open. Empty when it's gone or belongs to someone else.
    static func openFiles(of process: pid_t) -> [OpenFile] {
        let needed = proc_pidinfo(process, PROC_PIDLISTFDS, 0, nil, 0)
        guard needed > 0 else { return [] }
        // It may open more files meanwhile.
        var descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(needed) / MemoryLayout<proc_fdinfo>.stride + 32)
        let size = proc_pidinfo(process, PROC_PIDLISTFDS, 0, &descriptors, Int32(descriptors.count * MemoryLayout<proc_fdinfo>.stride))
        return descriptors.prefix(max(0, Int(size)) / MemoryLayout<proc_fdinfo>.stride).compactMap { descriptor in
            guard descriptor.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) else { return nil }
            var info = vnode_fdinfowithpath()
            let length = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
            guard proc_pidfdinfo(process, descriptor.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, length) == length else { return nil }
            let file = info.pvip.vip_vi.vi_stat
            guard mode_t(file.vst_mode) & S_IFMT == S_IFREG else { return nil }
            let path = withUnsafeBytes(of: &info.pvip.vip_path) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            return OpenFile(path: path, inode: file.vst_ino, size: file.vst_size, links: file.vst_nlink,
                            isWritable: info.pfi.fi_openflags & UInt32(FWRITE) != 0)
        }
    }

    /// Tells the downloads from the process's own databases and logs, which also say which synced folders it works for.
    static func transfers(in files: [OpenFile]) -> [SynologyTransfer] {
        let isRecord = { (file: OpenFile) in file.path.contains("/Application Support/SynologyDrive/") }
        let tasks = Set(files.filter(isRecord).compactMap { file -> Int64? in
            let parts = file.path.components(separatedBy: "/SynologyDrive/data/session/")
            return parts.count == 2 ? Int64(parts[1].prefix { $0 != "/" }) : nil
        })
        return files.filter { $0.isWritable && !isRecord($0) }
            .map { SynologyTransfer(taskIDs: tasks, file: $0.inode, size: $0.size, isDeleted: $0.links == 0) }
    }
}
