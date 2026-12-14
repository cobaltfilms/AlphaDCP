import XCTest
import AlphaSubDCPRead
@testable import AlphaDCPApp

/// A key file from elsewhere leaves only the keys that opened something here,
/// under a name that is not a path (security review 2026-12-01, DCP-M3).
final class ContentKeyKeepingTests: XCTestCase {

    private func key(_ id: UUID, cpl: UUID = UUID()) -> DCPKeyBundle.Key {
        .init(keyID: id, keyHex: "00112233445566778899aabbccddeeff", cplID: cpl, assetID: UUID())
    }

    func testOnlyTheKeysThatOpenedSomethingAreKept() throws {
        let used = UUID(), planted = UUID(), alsoPlanted = UUID()
        let file = DCPKeyBundle(packageName: "OtherFilm_FTR", contentTitle: "Other Film", createdISO8601: "",
                                keys: [key(planted), key(used), key(alsoPlanted)])
        let kept = try XCTUnwrap(DCPContentKeys.keepable(file, opening: [used]))
        XCTAssertEqual(kept.keys.map(\.keyID), ["urn:uuid:\(used.uuidString.lowercased())"])
        XCTAssertNil(DCPContentKeys.keepable(file, opening: [UUID()]), "nothing it opened, nothing kept")
    }

    func testANameFromAFileIsAFileName() throws {
        let id = UUID()
        for (name, expected) in [("../../Library/LaunchAgents/evil", "evil"), ("..", "Untitled"),
                                 ("", "Untitled"), ("FILM\u{0}_FTR", "FILM_FTR"), ("FILM_FTR", "FILM_FTR")] {
            let file = DCPKeyBundle(packageName: name, contentTitle: "t", createdISO8601: "", keys: [key(id)])
            XCTAssertEqual(DCPContentKeys.keepable(file, opening: [id])?.packageName, expected, name)
        }
    }
}
