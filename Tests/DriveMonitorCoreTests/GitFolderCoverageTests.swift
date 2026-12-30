import Testing
@testable import DriveMonitorCore

@Suite struct GitFolderCoverageTests {
    private static let cloudStorage = "/Users/me/Library/CloudStorage"
    private let tasks = [SynologyCatalog.SyncTask(id: 1, folder: "/Volumes/1TB/Code", isOnDemand: false),
                         SynologyCatalog.SyncTask(id: 2, folder: cloudStorage + "/SynologyDrive-Work", isOnDemand: true)]

    @Test(arguments: [
        ("/Volumes/1TB/Code", GitFolderCoverage.synced),
        ("/Volumes/1TB/Code/App", .synced),
        ("/Volumes/1TB", .synced), // It covers the synced folder inside it.
        ("/Volumes/1TB/Code Archive", .notSynced),
        ("/Users/me/Projects", .notSynced),
        (cloudStorage + "/SynologyDrive-Work", .onDemand),
        (cloudStorage + "/SynologyDrive-Work/Code/App", .onDemand),
        (cloudStorage, .onDemand),
        (cloudStorage + "/Dropbox/Code", .notSynced),
        // A backup inside a synced folder can contain the same folder names.
        ("/Volumes/1TB/Code/Backup" + cloudStorage + "/SynologyDrive-Work", .synced),
    ])
    func followsSynologysTasks(path: String, expected: GitFolderCoverage) {
        #expect(GitFolderCoverage.of(path, tasks: tasks, cloudStorage: Self.cloudStorage) == expected)
    }

    @Test func aFolderAboveBothKindsIsWorthWatching() {
        #expect(GitFolderCoverage.of("/Users/me", tasks: tasks + [.init(id: 3, folder: "/Users/me/Documents", isOnDemand: false)]) == .synced)
    }

    /// Without Synology's records only the location of its on-demand folders is certain.
    @Test func claimsNothingItCannotKnow() {
        func coverage(_ path: String) -> GitFolderCoverage { .of(path, tasks: nil, cloudStorage: Self.cloudStorage) }
        #expect(coverage(Self.cloudStorage + "/SynologyDrive-Work/Code") == .onDemand)
        #expect(coverage(Self.cloudStorage + "/Dropbox/Code") == .unknown)
        #expect(coverage("/Volumes/1TB/Code") == .unknown)
        #expect(GitFolderCoverage.of("/Volumes/1TB/Code", tasks: []) == .notSynced)
    }
}
