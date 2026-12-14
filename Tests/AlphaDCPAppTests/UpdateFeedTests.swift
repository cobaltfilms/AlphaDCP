import XCTest
import AlphaSubCore

/// AlphaDCP builds its updater with `UpdateManager()`, which follows
/// `UpdateFeed.forRunningApp`: the feed is chosen from the bundle identifier.
/// If this app's identifier ever stopped matching, AlphaDCP would quietly
/// follow AlphaSUB's appcast (and be offered AlphaSUB, which the signature
/// check would refuse).
final class UpdateFeedTests: XCTestCase {

    func testTheAppFollowsTheAlphaDCPFeed() throws {
        let plist = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/AlphaDCP-Info.plist")
        let info = try XCTUnwrap(NSDictionary(contentsOf: plist) as? [String: Any], "\(plist.path) unreadable")
        let identifier = try XCTUnwrap(info["CFBundleIdentifier"] as? String)

        let feed = UpdateFeed.builtIn(forBundleIdentifier: identifier)
        XCTAssertEqual(feed, .alphaDCP, identifier)
        XCTAssertNotEqual(feed, .alphaSub)
        XCTAssertEqual(feed.stableAppcast.lastPathComponent, "appcast-dcp.json")
        XCTAssertEqual(feed.betaAppcast.lastPathComponent, "appcast-dcp-beta.json")
        XCTAssertTrue(feed.releaseTagPrefixes.contains("alphadcp-v"))
    }
}
