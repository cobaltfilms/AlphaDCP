import XCTest
import AlphaSubDCPRead
import AlphaDCPKit
@testable import AlphaDCPApp

/// An export from ticked subtitle tracks writes each track over the first
/// CPL's picture and sound. Whose subtitle a track is decides whether that is
/// right: the track of the second CPL of an imported package belongs to that
/// CPL's film, and was written under the first CPL's.
final class ExportTrackOwnersTests: XCTestCase {

    private func composition(_ title: String, subtitle track: UUID? = nil) -> DCPComposition {
        var reel = DCPReel(uuid: UUID())
        if let track {
            var slot = DCPAssetRef(kind: .subtitle, editRateNum: 24, editRateDen: 1,
                                   intrinsicDuration: 240, entryPoint: 0, duration: 240)
            slot.sourceTrackID = track
            reel.subtitle = slot
        }
        return DCPComposition(uuid: UUID(), standard: .smpte, title: title,
                              editRateNum: 24, editRateDen: 1, reels: [reel])
    }

    private func source(_ id: UUID, composition: UUID? = nil,
                        binding: DCPSubtitleSource.Binding = .compositionTime) -> DCPSubtitleSource {
        DCPSubtitleSource(id: id, name: "FR", language: "fr",
                          origin: .embedded(entry: "subtitles/\(id.uuidString).json"),
                          binding: binding, compositionID: composition)
    }

    func testATrackOnAReelBelongsToThatCPL() {
        let track = UUID()
        let first = composition("CPL 1"), second = composition("CPL 2", subtitle: track)
        let project = DCPProject(title: "P", compositions: [first, second],
                                 subtitleSources: [source(track)])
        XCTAssertEqual(ExportWindowRequests.owners(of: track, in: project), [second.uuid])
    }

    func testATrackReadOutOfAnImportedCPLBelongsToIt() {
        let track = UUID()
        let first = composition("CPL 1"), second = composition("CPL 2")
        let project = DCPProject(title: "P", compositions: [first, second],
                                 subtitleSources: [source(track, composition: second.uuid)])
        XCTAssertEqual(ExportWindowRequests.owners(of: track, in: project), [second.uuid])
    }

    func testATrackBoundToAReelBelongsToThatReelsCPL() {
        let track = UUID()
        let first = composition("CPL 1"), second = composition("CPL 2")
        let bound = source(track, binding: .reelLocal(compositionID: second.uuid, reelIndex: 0))
        let project = DCPProject(title: "P", compositions: [first, second], subtitleSources: [bound])
        XCTAssertEqual(ExportWindowRequests.owners(of: track, in: project), [second.uuid])
    }

    func testATrackThatOnlySitsInTheAssetsBelongsToNoCPL() {
        let track = UUID()
        let project = DCPProject(title: "P", compositions: [composition("CPL 1")],
                                 subtitleSources: [source(track)])
        XCTAssertTrue(ExportWindowRequests.owners(of: track, in: project).isEmpty)
    }
}
