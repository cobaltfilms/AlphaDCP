import XCTest
import AlphaSubDCPRead
@testable import AlphaDCPApp

/// Which value a KeyId gets is never decided by the order of the key files
/// (security review 2026-12-02, M-1): a KeyId is public, so a foreign file can
/// name it with another value.
final class ContentKeyMergingTests: XCTestCase {

    private let genuine = "00112233445566778899aabbccddeeff"
    private let foreign = "ffeeddccbbaa99887766554433221100"

    private func data(_ hex: String) -> Data {
        Data(stride(from: 0, to: hex.count, by: 2).map {
            UInt8(hex[hex.index(hex.startIndex, offsetBy: $0)...].prefix(2), radix: 16)!
        })
    }

    private func bundle(_ id: UUID, _ hex: String) -> DCPKeyBundle {
        DCPKeyBundle(packageName: "P", contentTitle: "P", createdISO8601: "",
                     keys: [.init(keyID: id, keyHex: hex, cplID: UUID(), assetID: UUID())])
    }

    func testALoneValueIsUsed() {
        let id = UUID()
        let merged = DCPContentKeys.merging([bundle(id, genuine)], into: [:], needing: [id])
        XCTAssertEqual(merged.added, 1)
        XCTAssertEqual(merged.opened, [id])
        XCTAssertEqual(merged.keys[id], data(genuine))
    }

    func testDisagreeingFilesGiveNoKeyWhateverTheirOrder() {
        let id = UUID()
        for order in [[bundle(id, genuine), bundle(id, foreign)],
                      [bundle(id, foreign), bundle(id, genuine)]] {
            let merged = DCPContentKeys.merging(order, into: [:], needing: [id])
            XCTAssertNil(merged.keys[id], "the first file must not win")
            XCTAssertEqual(merged.added, 0)
            XCTAssertEqual(merged.conflicts, [id])
        }
    }

    func testAKeyAlreadyHeldIsNotReplaced() {
        let id = UUID()
        let held = data(genuine)
        let merged = DCPContentKeys.merging([bundle(id, foreign)], into: [id: held], needing: [id])
        XCTAssertEqual(merged.keys[id], held)
        XCTAssertEqual(merged.added, 0)
    }

    func testOnlyNeededKeyIDsAreTaken() {
        let id = UUID(), other = UUID()
        let merged = DCPContentKeys.merging([bundle(other, genuine)], into: [:], needing: [id])
        XCTAssertTrue(merged.keys.isEmpty)
    }

    func testAnEssenceThatCannotBeReadSettlesNothing() {
        let id = UUID()
        let missing = URL(fileURLWithPath: "/nonexistent/track.mxf")
        let merged = DCPContentKeys.merging([bundle(id, genuine), bundle(id, foreign)], into: [:],
                                            needing: [id], essence: [id: [missing]])
        XCTAssertNil(merged.keys[id])
        XCTAssertEqual(merged.conflicts, [id])
    }
}
