import XCTest

/// The meter banks' short headers stand in where "Source" and "Output" are
/// cut ("SOUR…", "SO…" in French): they must be short in every language.
final class AudioMeterShortCaptionTests: XCTestCase {
    func testTheShortHeadersAreAtMostFourLettersInEveryLanguage() throws {
        let catalog = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Localization/AlphaDCP.xcstrings")
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: catalog)) as? [String: Any]
        let strings = try XCTUnwrap(json?["strings"] as? [String: Any])
        for key in ["Src", "Out"] {
            XCTAssertLessThanOrEqual(key.count, 4)
            let entry = try XCTUnwrap(strings[key] as? [String: Any], "\(key) is not in the catalog")
            let localizations = try XCTUnwrap(entry["localizations"] as? [String: Any])
            XCTAssertEqual(Set(localizations.keys), ["fr", "de", "nl", "es", "pt", "it"])
            for (language, value) in localizations {
                let text = ((value as? [String: Any])?["stringUnit"] as? [String: Any])?["value"] as? String
                let unwrapped = try XCTUnwrap(text, "\(key) has no \(language) value")
                XCTAssertFalse(unwrapped.isEmpty)
                XCTAssertLessThanOrEqual(unwrapped.count, 4, "\(key) in \(language): \(unwrapped)")
            }
        }
    }
}
