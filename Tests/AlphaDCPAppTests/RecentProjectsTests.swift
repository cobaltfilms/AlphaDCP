import XCTest
@testable import AlphaDCPApp

/// The list behind Home, Find Project (⌘⇧K) and Reopen Last Project (⌘⌥⇧K).
@MainActor
final class RecentProjectsTests: XCTestCase {

    private var dir: URL!
    private var suite: String!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("RecentProjectsTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        suite = "RecentProjectsTests-\(UUID().uuidString)"
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
        UserDefaults.standard.removePersistentDomain(forName: suite)
    }

    private func store() -> RecentProjects { RecentProjects(defaults: UserDefaults(suiteName: suite)!) }

    private func project(_ name: String, in folder: String = "") throws -> URL {
        let parent = folder.isEmpty ? dir! : dir.appendingPathComponent(folder)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let url = parent.appendingPathComponent("\(name).alphadcp")
        FileManager.default.createFile(atPath: url.path, contents: Data("x".utf8))
        return url
    }

    func testNewestFirstWithoutDuplicates() throws {
        let recents = store()
        let a = try project("Untitled Feature"), b = try project("Silence")
        recents.note(a)
        recents.note(b)
        recents.note(a)
        XCTAssertEqual(recents.entries.map(\.title), ["Untitled Feature", "Silence"])
    }

    func testTheListIsCapped() throws {
        let recents = store()
        for i in 0..<(RecentProjects.limit + 5) { recents.note(try project("P\(i)")) }
        XCTAssertEqual(recents.entries.count, RecentProjects.limit)
        XCTAssertEqual(recents.entries.first?.title, "P\(RecentProjects.limit + 4)")
    }

    func testTheListSurvivesARelaunch() throws {
        store().note(try project("Untitled Feature"))
        XCTAssertEqual(store().entries.map(\.title), ["Untitled Feature"])
    }

    func testReopenLastSkipsTheOpenProjectAndMissingFiles() throws {
        let recents = store()
        let old = try project("Old"), gone = try project("Gone"), open = try project("Open")
        recents.note(old)
        recents.note(gone)
        recents.note(open)
        try FileManager.default.removeItem(at: gone)
        XCTAssertEqual(recents.mostRecent(excluding: open)?.title, "Old")
        XCTAssertEqual(recents.entries.first { $0.title == "Gone" }?.exists, false, "a missing file stays listed")
    }

    func testSearchNeedsEveryWordInTheNameOrFolderAndRanksNameStartsFirst() throws {
        let recents = store()
        recents.note(try project("Harbour of Silence", in: "Projects/Été"))
        recents.note(try project("Silence at Sea", in: "Projects/Cobalt"))
        recents.note(try project("Untitled Feature", in: "Features"))

        XCTAssertEqual(RecentProjects.matching(recents.entries, query: "silence").map(\.title),
                       ["Silence at Sea", "Harbour of Silence"], "a name starting with the word comes first")
        XCTAssertEqual(RecentProjects.matching(recents.entries, query: "silence ete").map(\.title),
                       ["Harbour of Silence"], "every word, in the name or the folder, accents ignored")
        XCTAssertEqual(RecentProjects.matching(recents.entries, query: "").count, 3)
        XCTAssertTrue(RecentProjects.matching(recents.entries, query: "zzz").isEmpty)
    }
}
