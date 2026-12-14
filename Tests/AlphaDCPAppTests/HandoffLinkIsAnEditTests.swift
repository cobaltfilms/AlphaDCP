import XCTest
import AlphaSubCore
import AlphaSubDCPWrite
import AlphaDCPKit
@testable import AlphaDCPApp

/// The link to an AlphaSUB session is stored in the project, so that a quit
/// does not sever it silently. A stored thing that changed is an unsaved
/// change: dropping the link has to say so, and dropping one that was never
/// there must not.
@MainActor
final class HandoffLinkIsAnEditTests: XCTestCase {

    private func importedModel() throws -> AlphaDCPModel {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("alphadcp-handofflink-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }

        var track = Track(name: "FR", language: "fr")
        track.frameRate = .fps24
        track.subtitles = [Subtitle(startTime: Timecode.fromSeconds(1, frameRate: .fps24),
                                    endTime: Timecode.fromSeconds(3, frameRate: .fps24),
                                    textBlocks: [TextBlock(plainText: "Bonjour")])]
        let request = DCPPackageWriter.Request(
            packageName: "HandoffLink", contentKind: "feature",
            reels: [DCPPackageWriter.ReelSubtitles(track: track)],
            frameRate: .fps24)
        let package = try DCPPackageWriter.write(request, into: directory).packageURL
        let model = AlphaDCPModel()
        XCTAssertTrue(model.importDCP(at: package))
        XCTAssertFalse(model.isDirty)
        return model
    }

    func testDroppingAStoredLinkIsAnEdit() throws {
        let model = try importedModel()
        let store = try XCTUnwrap(model.store)
        let sourceID = try XCTUnwrap(store.project.subtitleSources.first?.id)
        // Behind the model's back: the fixture, not an edit.
        store.setHandoffLink(sourceID: sourceID,
                             archive: URL(fileURLWithPath: "/tmp/handoff-link.alphasub"))
        XCTAssertFalse(model.isDirty)

        model.stopEditingInAlphaSub(sourceID: sourceID)

        XCTAssertNil(store.project.handoffLinks)
        XCTAssertTrue(model.isDirty)
    }

    func testDroppingALinkThatWasNeverThereIsNot() throws {
        let model = try importedModel()
        let sourceID = try XCTUnwrap(model.store?.project.subtitleSources.first?.id)

        model.stopEditingInAlphaSub(sourceID: sourceID)

        XCTAssertFalse(model.isDirty)
    }
}
