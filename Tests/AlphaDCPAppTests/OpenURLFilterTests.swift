import XCTest
@testable import AlphaDCPApp

/// Only file URLs reach `model.open` (security review 2026-12-01, DCP-L7):
/// the unused `alphadcp://` scheme handed a link's path to the importer.
final class OpenURLFilterTests: XCTestCase {

    func testOnlyFileURLsAreOpened() throws {
        let file = URL(fileURLWithPath: "/Volumes/DCP/FILM_FTR")
        let urls = [URL(string: "alphadcp:///Users/someone/Library/Application%20Support/AlphaSub/DCPKeys/x.dcpdig")!,
                    URL(string: "https://example.com/FILM_FTR")!, file]
        XCTAssertEqual(AppDelegate.openable(urls), [file])
    }

    func testTheSchemeIsNotRegistered() throws {
        let plist = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/AlphaDCP-Info.plist")
        let info = try XCTUnwrap(NSDictionary(contentsOf: plist))
        XCTAssertNil(info["CFBundleURLTypes"])
    }
}
