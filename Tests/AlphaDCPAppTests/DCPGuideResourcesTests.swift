import XCTest
@testable import AlphaDCPApp

/// Help ▸ AlphaDCP User Guide loads `UserGuide/index.html` out of this
/// target's SPM resource bundle. The bundle is named after the package, and
/// the package was renamed when the app moved into its own repository; the
/// resolver kept the old name and every release up to 1.2.5 opened the Help
/// window on "User Guide not available" while shipping the whole guide.
///
/// Under `swift test` the bundle sits beside the test runner in `.build/debug`,
/// exactly where a stale name fails to find it — so this is the check.
final class DCPGuideResourcesTests: XCTestCase {

    func testGuideDirectoryIsFoundInTheBuiltResourceBundle() throws {
        let dir = try XCTUnwrap(DCPGuideResources.guideDirectoryURL(),
                                "the resolver looks for a bundle the build does not produce")
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("index.html").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("guide.css").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("img").path),
                      "the screenshots ship beside the page")
    }

    func testEveryInterfaceLanguageHasAGuide() throws {
        for lang in ["en", "fr", "de", "nl", "es", "pt", "it"] {
            let url = try XCTUnwrap(DCPGuideResources.indexURL(language: lang), lang)
            let expected = lang == "en" ? "index.html" : "index.\(lang).html"
            XCTAssertEqual(url.lastPathComponent, expected, lang)
        }
    }

    func testUnknownLanguageFallsBackToEnglish() throws {
        let url = try XCTUnwrap(DCPGuideResources.indexURL(language: "xx"))
        XCTAssertEqual(url.lastPathComponent, "index.html")
    }

    func testAvailableLanguagesListsTheBundledTranslations() {
        XCTAssertEqual(DCPGuideResources.availableLanguages(), ["de", "en", "es", "fr", "it", "nl", "pt"])
    }
}
