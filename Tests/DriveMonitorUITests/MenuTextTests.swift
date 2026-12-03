import Testing
@testable import DriveMonitorUI

@Suite struct MenuTextTests {
    @Test func shortTextIsUnchanged() {
        #expect(MenuText.truncated("Report.pdf") == "Report.pdf")
        #expect(MenuText.wrapped("Free space is low.") == ["Free space is low."])
        #expect(MenuText.wrapped("") == [])
    }

    @Test func truncationKeepsBothEndsWithinTheLimit() {
        let name = "Quarterly Board Presentation Final Final v12 (Exported Copy).mov"
        let shortened = MenuText.truncated(name, limit: 30)
        #expect(shortened.count == 30)
        #expect(shortened.hasPrefix("Quarterly"))
        #expect(shortened.hasSuffix("Copy).mov"))
        #expect(shortened.contains("…"))
    }

    @Test func wrappingRespectsWidthAndLineLimit() {
        let text = "Free space is below your 100 GiB warning threshold. Each repair still checks the space it needs before copying."
        let lines = MenuText.wrapped(text, width: 40)
        #expect(lines.count == 3)
        #expect(lines.allSatisfy { $0.count <= 40 })
        #expect(lines.joined(separator: " ") == text)

        let capped = MenuText.wrapped(text, width: 20, maxLines: 2)
        #expect(capped.count == 2)
        #expect(capped[1].hasSuffix("…"))
    }

    @Test func longWordsAreShortenedInsteadOfWideningTheMenu() {
        let path = "/Users/someone/Library/CloudStorage/SynologyDrive-Team/Projects/2026/Very/Deep/Folder/file.mov"
        let lines = MenuText.wrapped("Could not read \(path)", width: 40)
        #expect(lines.allSatisfy { $0.count <= 40 })
        #expect(lines.last?.hasSuffix("file.mov") == true)
    }
}
