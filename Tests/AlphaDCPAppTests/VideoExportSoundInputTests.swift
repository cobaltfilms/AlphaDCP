import XCTest
import AlphaSubDCPRead
import AlphaSubDCPWrite
import AlphaDCPKit
@testable import AlphaDCPApp

/// Export Video can carry a DCP's 5.1 as it is. It takes the first six
/// channels of the composition's sound files for L R C LFE Ls Rs — true of a
/// package, not of a project whose sound came in as files routed channel by
/// channel: there the reels point at those files, in their own order, and the
/// DCP's order exists only once the package is written. Such a project is
/// said to be routed, and is offered the stereo mix only.
@MainActor
final class VideoExportSoundInputTests: XCTestCase {

    private func composition() -> DCPComposition {
        var comp = DCPComposition(standard: .smpte, title: "Film", editRateNum: 24, editRateDen: 1)
        comp.reels = [DCPReel(picture: DCPAssetRef(kind: .picture, editRateNum: 24,
                                                   intrinsicDuration: 240, duration: 240))]
        comp.metadata.mainSoundConfiguration = "51/L,R,C,LFE,Ls,Rs"
        return comp
    }

    func testAPackageOpenedAsItIsIsNotRouted() {
        let model = AlphaDCPModel()
        model.store = DCPProjectStore(project: DCPProject(title: "t", compositions: [composition()]))
        XCTAssertFalse(model.videoExportInput.dcpSoundIsRouted)
        // What its CPL states goes with it: that is what the 5.1 is offered on.
        XCTAssertEqual(model.videoExportInput.dcpCompositions.first?.metadata.mainSoundConfiguration,
                       "51/L,R,C,LFE,Ls,Rs")
    }

    func testAProjectWithRoutedSoundSaysSo() {
        let model = AlphaDCPModel()
        model.store = DCPProjectStore(project: DCPProject(title: "t", compositions: [composition()]))
        model.store?.setAudioRouting(DCPAudioRouting(soundfieldGroup: .fiveOne))
        XCTAssertTrue(model.videoExportInput.dcpSoundIsRouted)
    }

    func testNoProjectIsNotRouted() {
        XCTAssertFalse(AlphaDCPModel().videoExportInput.dcpSoundIsRouted)
    }
}
