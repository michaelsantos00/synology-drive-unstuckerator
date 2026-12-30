import Darwin
import Foundation
import Testing
@testable import DriveMonitorCore

@Suite struct EmptiedFileTests {
    @Test func findsAFileThatIsEmptyHereButNotAtSynology() throws {
        let drive = try SynologyStandIn(); defer { drive.remove() }
        let url = try drive.addEmptiedFile("Client/Reel.mov", "footage")
        let file = try #require(try drive.emptied("Client/Reel.mov"))
        #expect(file.path == url.path && file.filename == "Reel.mov")
        #expect(file.size == 7)
        #expect(file.hash == SynologyStandIn.hash(Data("footage".utf8)))
        #expect(!file.isOnlineOnly)
    }

    @Test func leavesEveryOtherFileAlone() throws {
        let drive = try SynologyStandIn(); defer { drive.remove() }
        try drive.addFile("Healthy.mov", "footage")
        #expect(try drive.emptied("Healthy.mov") == nil)
        // Empty at Synology as well.
        try drive.addFile("Placeholder.txt", "")
        #expect(try drive.emptied("Placeholder.txt") == nil)
        // Someone just emptied this one, so its date is new and Synology hasn't heard of it yet.
        let cleared = try drive.addFile("Notes.txt", "notes")
        try Data().write(to: cleared)
        #expect(try drive.emptied("Notes.txt") == nil)
        // Not at Synology yet.
        try Data().write(to: drive.folder.appendingPathComponent("New.txt"))
        #expect(try drive.emptied("New.txt") == nil)
        #expect(try drive.emptied("Missing.mov") == nil)
    }

    @Test func searchReturnsOnlyEmptyRegularFiles() throws {
        let drive = try SynologyStandIn(); defer { drive.remove() }
        try drive.addFile("Full.mov", "footage")
        let empty = try drive.addFile("Deep/Er/Empty.mov", "")
        try drive.addFile("Deep/Empty.__requeued-20261230-101500.mov", "")
        try FileManager.default.createDirectory(at: drive.folder.appendingPathComponent("Empty folder"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: drive.folder.appendingPathComponent("Link.mov"), withDestinationURL: empty)
        let search = try EmptyFileSearch.files(in: drive.folder.path)
        #expect(search.empty == [empty.path] && search.unread.isEmpty)
    }

    @Test func searchNamesTheFoldersItCannotRead() throws {
        let drive = try SynologyStandIn(); defer { drive.remove() }
        for name in ["Open", "Work/Locked", "Work/Names only"] { try drive.addFile("\(name)/Empty.mov", "") }
        let locked = drive.folder.appendingPathComponent("Work/Locked").path, namesOnly = drive.folder.appendingPathComponent("Work/Names only").path
        chmod(locked, 0)
        chmod(namesOnly, 0o400)
        defer { for path in [locked, namesOnly] { chmod(path, 0o700) } }
        let search = try EmptyFileSearch.files(in: drive.folder.path)
        #expect(search.empty == [drive.folder.appendingPathComponent("Open/Empty.mov").path])
        #expect(search.unread == [locked, namesOnly])
        // It's this whole folder now, so the search has no result at all.
        #expect(throws: POSIXError.self) { try EmptyFileSearch.files(in: locked) }
    }

    @Test func findsAFileThatWasMovedButNotOneThatWasThrownAway() throws {
        let drive = try SynologyStandIn(); defer { drive.remove() }
        let file = try drive.addFile("Client/Reel.mov", "footage"), inode = try #require(LocalFileState(file.path)).inode
        // macOS answers with /private/var for /var, so only the end is compared.
        let place = {
            switch try LocalFileState.place(ofInode: inode, onVolumeOf: drive.folder.path) {
            case .path(let path): path.split(separator: "/").suffix(2).joined(separator: "/")
            case .hidden: "hidden"
            case .gone: "gone"
            }
        }
        #expect(try place() == "Client/Reel.mov")
        let renamed = drive.folder.appendingPathComponent("Renamed"), trash = drive.root.appendingPathComponent(".Trash")
        try FileManager.default.moveItem(at: file.deletingLastPathComponent(), to: renamed)
        #expect(try place() == "Renamed/Reel.mov")
        chmod(renamed.path, 0)
        defer { chmod(renamed.path, 0o700) }
        #expect(try place() == "hidden")
        chmod(renamed.path, 0o700)
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        let thrownAway = trash.appendingPathComponent("Reel.mov")
        try FileManager.default.moveItem(at: renamed.appendingPathComponent("Reel.mov"), to: thrownAway)
        #expect(try place() == "gone")
        // A deleted file still exists for as long as an app has it open.
        let putBack = renamed.appendingPathComponent("Reel.mov")
        try FileManager.default.moveItem(at: thrownAway, to: putBack)
        #expect(try place() == "Renamed/Reel.mov")
        let app = try FileHandle(forWritingTo: putBack)
        defer { try? app.close() }
        try FileManager.default.removeItem(at: putBack)
        #expect(try place() == "gone")
        #expect(throws: POSIXError(.ENOENT)) { try LocalFileState.place(ofInode: inode, onVolumeOf: drive.root.appendingPathComponent("Missing").path) }
    }

    @Test func searchPutsBackTheThreadsDownloadSetting() throws {
        let drive = try SynologyStandIn(); defer { drive.remove() }
        let before = getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD)
        _ = try EmptyFileSearch.files(in: drive.folder.path)
        #expect(getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD) == before)
    }

    @Test(arguments: [("//me@nas.local/Work", "Work"), ("//GUEST:@10.0.0.2/Client%20Work", "Client Work"),
                      ("//me@nas.local/Work/Sub", nil), ("/dev/disk3s1", nil), ("//nas.local", nil)] as [(String, String?)])
    func readsShareNames(source: String, name: String?) {
        #expect(MountedShares.shareName(source) == name)
    }

    @Test func readsTheRealMountListWithoutFindingAnUnknownShare() {
        #expect(MountedShares.folders(named: "No share has this name \(UUID().uuidString)").isEmpty)
    }

    /// What macOS reported for one of the files this feature was written for.
    @Test func acceptsTheStatusMacOSReportsForAnEmptiedFile() {
        let output = """
        Evaluating actions against {
            fileproviderItems =     (
                        {
                    capabilities = 536870959;
                    displayName = "Sign Off.mov";
                    documentSize = 0;
                    inheritedUserInfo =             {
                    };
                    isDownloaded = 1;
                    isExcludedFromSync = 0;
                    isSyncPaused = 0;
                    isUploaded = 1;
                    isUploading = 0;
                    itemIdentifier = 992251688333127738;
                    versionIdentifier = {length = 32, bytes = 0x64643039 37653232 39663430 30336230 ... 30356635 62666661 };
                }
            );
        }
        """
        let status = FileProviderParser.parse(output)
        #expect(EvaluationClassification.classify(status) == .uploaded)
        guard case .item(let item) = status else { Issue.record("Not an item"); return }
        #expect(item.itemIdentifier == "992251688333127738")
    }
}
