import XCTest
import AlphaSubDCPRead
@testable import AlphaDCPKit

/// A VF references an OV's picture and sound: only a project with existing
/// track files can be one. A project built from linked videos is an OV.
final class VersionFileAvailabilityTests: XCTestCase {

    private func project(linkedPicture: Bool, linkedSound: Bool) -> DCPProject {
        var picture = DCPAssetRef(kind: .picture, editRateNum: 24, intrinsicDuration: 100, duration: 100)
        var sound = DCPAssetRef(kind: .sound, editRateNum: 24, intrinsicDuration: 100, duration: 100)
        if linkedPicture { picture.sourceTrackID = UUID() }
        if linkedSound { sound.sourceTrackID = UUID() }
        let comp = DCPComposition(uuid: UUID(), standard: .interop, title: "T",
                                  reels: [DCPReel(picture: picture, sound: sound)])
        return DCPProject(title: "T", compositions: [comp])
    }

    func testAProjectFromLinkedMediaCanOnlyBeAnOV() {
        XCTAssertFalse(project(linkedPicture: true, linkedSound: true).canBeVersionFile)
    }

    func testAProjectWithExistingTrackFilesCanBeAVF() {
        XCTAssertTrue(project(linkedPicture: false, linkedSound: false).canBeVersionFile)
        XCTAssertTrue(project(linkedPicture: true, linkedSound: false).canBeVersionFile,
                      "an existing sound track file is enough to reference")
    }

    func testAnEmptyProjectCannotBeAVF() {
        XCTAssertFalse(DCPProject(title: "T", compositions: []).canBeVersionFile)
    }
}
