import XCTest
import AlphaSubCore
import AlphaSubDCPRead
import AlphaSubDCPNaming
@testable import AlphaDCPKit

/// Update DCP saves the compositions into the package and nothing else, so
/// it may clear the edited mark only for those (GitHub issue
/// cobaltfilms/AlphaDCP#9).
final class UpdateDCPScopeTests: XCTestCase {

    private func baseline() -> DCPProject {
        DCPProject(title: "Project", standard: .smpte,
                   compositions: [DCPComposition(standard: .smpte, title: "CPL",
                                                 editRateNum: 24, editRateDen: 1, reels: [])])
    }

    func testCompositionAndMetadataEditsAreWhatUpdateDCPSaves() {
        let saved = baseline()
        var edited = saved
        edited.compositions[0].title = "CPL v2"
        edited.cplMetadata.contentTitleText = "Title"
        edited.markers = [DCPMarkerSet(compositionID: edited.compositions[0].uuid, reelIndex: 0)]
        XCTAssertFalse(edited.hasChangesUpdateDCPDoesNotSave(since: saved))
    }

    func testTheEncryptionChoiceIsNotSavedByUpdateDCP() {
        let saved = baseline()
        var edited = saved
        edited.packaging.encrypt = true
        edited.compositions[0].title = "CPL v2"
        XCTAssertTrue(edited.hasChangesUpdateDCPDoesNotSave(since: saved))

        // After the update the compositions are the new reference; the
        // encryption change is still the one difference.
        let next = edited.absorbingUpdateDCPScope(into: saved)
        XCTAssertEqual(next.compositions, edited.compositions)
        XCTAssertFalse(next.packaging.encrypt)
        XCTAssertTrue(edited.hasChangesUpdateDCPDoesNotSave(since: next))
    }
}
