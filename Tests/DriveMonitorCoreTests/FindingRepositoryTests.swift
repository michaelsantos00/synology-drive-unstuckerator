import Foundation
import Testing
@testable import DriveMonitorCore

@Suite struct FindingRepositoryTests {
    @Test func allTypesAndSelectedTypesRoundTripThroughDiskStore() async throws {
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = WatchedRootSnapshot(id: UUID(), path: "/fixture/design", displayName: "Design", enabled: true,
            extensions: ["*", "mp4", "psb"], ignorePatterns: ["*.skip"], minimumStableAge: 300, automaticRequeueEnabled: false)
        do {
            let repository = try FindingRepository(inMemory: false, storageDirectory: directory)
            try await repository.save(root: root)
        }
        let reopened = try FindingRepository(inMemory: false, storageDirectory: directory)
        #expect(try await reopened.roots() == [root])
        #expect(try await reopened.roots().first?.checksAllFileTypes == true)
    }

    @Test func testRepositoryRoundTrip() async throws {
        let repository = try FindingRepository(inMemory: true)
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let root = WatchedRootSnapshot(id: UUID(), path: "/fixture/media", displayName: "Media", enabled: true,
            extensions: ["mp4", "mov"], ignorePatterns: ["*_segment_*"], minimumStableAge: 60, automaticRequeueEnabled: false)
        var finding = FindingSnapshot(id: UUID(), canonicalPath: "/fixture/media/episode.mp4", filename: "episode.mp4",
            rootIdentifier: root.id, resourceIdentifier: Data([1, 2, 3]), inode: 42, fileProviderItemIdentifier: "provider-item",
            fileSize: 4096, modificationDate: date, firstDetectedAt: date, lastCheckedAt: date,
            lastConfirmedAt: date, errorDomain: "NSFileProviderErrorDomain", errorCode: -2005,
            providerState: "Permanent upload failure", confirmationCount: 2, attemptCount: 0,
            disposition: .existingNeedsReview, eligibilityBlockReason: "Review the first-launch baseline.",
            sourceSHA256: "source-fixture-hash", retryPath: "/fixture/media/retry.mp4", retryItemIdentifier: "retry-item",
            retrySHA256: "retry-fixture-hash", uploadVerifiedAt: date, rawDiagnostic: "fixture diagnostic")
        let event = ActivityEvent(id: UUID(), timestamp: date, kind: .findingDetected, findingID: finding.id,
            summary: "Existing upload failure", details: "First-launch baseline", result: "existingNeedsReview")
        try await repository.save(root: root)
        try await repository.upsert(finding)
        try await repository.append(event)
        #expect(try await repository.findings(matching: nil) == [finding])
        #expect(try await repository.findings(matching: .existingNeedsReview) == [finding])
        #expect(try await repository.findings(matching: .actionable).isEmpty)
        #expect(try await repository.events() == [event])
        #expect(try await repository.roots() == [root])
        finding.disposition = .ignored
        try await repository.upsert(finding)
        try await repository.append(event)
        #expect(try await repository.findings(matching: nil) == [finding])
        #expect(try await repository.events().count == 1)
        var acknowledged = root
        acknowledged.baselineCompletedAt = date
        try await repository.save(root: acknowledged)
        #expect(try await repository.roots() == [acknowledged])
        #expect(try await repository.findings(matching: nil).first?.disposition == .ignored)
    }

    @Test func aRecheckWithTheSameResultIsSavedWithTheNextEntry() async throws {
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let repository = try FindingRepository(inMemory: false, storageDirectory: directory)
        func saved() async throws -> [FindingSnapshot] {
            try await FindingRepository(inMemory: false, storageDirectory: directory).findings()
        }
        func row(_ name: String, checked: TimeInterval) -> FindingSnapshot {
            FindingSnapshot(id: UUID(), canonicalPath: "/fixture/media/\(name)", filename: name, rootIdentifier: UUID(), fileSize: 4096,
                modificationDate: Date(timeIntervalSince1970: 1_800_000_000), firstDetectedAt: Date(timeIntervalSince1970: 1_800_000_000),
                lastCheckedAt: Date(timeIntervalSince1970: 1_800_000_000 + checked), providerState: "Excluded from sync",
                confirmationCount: 0, attemptCount: 0, disposition: .compatibilityBlocked)
        }
        let first = row("first.mp4", checked: 0), second = row("second.mp4", checked: 1)
        try await repository.upsert(first)
        try await repository.upsert(second)
        #expect(try await saved() == [second, first])

        var checked = first
        checked.lastCheckedAt += 300
        checked.rawDiagnostic = "The same answer in other words"
        try await repository.upsert(checked)
        #expect(try await repository.findings() == [checked, second]) // reads show it at once, in the right order
        #expect(try await repository.findings(at: first.canonicalPath) == [checked])
        #expect(try await saved() == [second, first])
        try await repository.append(ActivityEvent(id: UUID(), timestamp: Date(), kind: .scan, summary: "Recent-file scan completed."))
        #expect(try await saved() == [checked, second])

        checked.lastCheckedAt += 300
        checked.disposition = .ignored
        try await repository.upsert(checked)
        #expect(try await saved() == [checked, second]) // anything else is saved right away
    }

    @Test func testOnDiskStoreStaysOutsideCloudStorage() throws {
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let repository = try FindingRepository(inMemory: false, storageDirectory: directory)
        _ = repository
        #expect(FileManager.default.fileExists(atPath: directory.appendingPathComponent("Findings.store").path))
        #expect(!directory.path.contains("CloudStorage"))
    }
}
