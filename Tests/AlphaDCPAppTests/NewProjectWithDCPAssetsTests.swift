import XCTest
import AlphaSubCore
import AlphaSubFormats
import AlphaDCPKit
@testable import AlphaDCPApp

/// An InterOp package brought in "with its assets" came without its
/// subtitles. Its CineCanvas XML went to the bin as a file of 0 frames that no
/// reel can hold; it now arrives as a subtitle track with its cues, as Import
/// Subtitles… makes it.
@MainActor
final class NewProjectWithDCPAssetsTests: XCTestCase {

    private var folder: URL!

    override func setUpWithError() throws {
        registerAllFormats()   // what the app does at launch
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("iop-assets-\(UUID().uuidString)")
        let subDir = folder.appendingPathComponent("1494250b")
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        try """
        <?xml version="1.0" encoding="UTF-8"?>
        <AssetMap xmlns="http://www.digicine.com/PROTO-ASDCP-AM-20040311#"><Id>urn:uuid:00000000-0000-0000-0000-000000000001</Id></AssetMap>
        """.write(to: folder.appendingPathComponent("ASSETMAP"), atomically: true, encoding: .utf8)
        try """
        <?xml version="1.0" encoding="UTF-8"?>
        <DCSubtitle Version="1.1">
        <SubtitleID>2f3a1c00-0000-4000-8000-000000000001</SubtitleID>
        <MovieTitle>TEST</MovieTitle>
        <ReelNumber>1</ReelNumber>
        <Language>EN</Language>
        <LoadFont Id="F1" URI="Arial.ttf"></LoadFont>
        <Font Id="F1" Color="FFFFFFFF" Weight="normal" Size="40">
        <Subtitle SpotNumber="1" TimeIn="00:00:01:000" TimeOut="00:00:02:000" FadeUpTime="0" FadeDownTime="0">
        <Text VPosition="8.0" HAlign="center" HPosition="0.0" VAlign="bottom">First line.</Text>
        </Subtitle>
        <Subtitle SpotNumber="2" TimeIn="00:00:03:000" TimeOut="00:00:04:000" FadeUpTime="0" FadeDownTime="0">
        <Text VPosition="8.0" HAlign="center" HPosition="0.0" VAlign="bottom">Second line.</Text>
        </Subtitle>
        </Font>
        </DCSubtitle>
        """.write(to: subDir.appendingPathComponent("1494250b_sub.xml"), atomically: true, encoding: .utf8)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    func testRecognisesTheSubtitleXMLButNotThePackaging() {
        XCTAssertTrue(AssetImportService.isDCPSubtitleXML(
            folder.appendingPathComponent("1494250b/1494250b_sub.xml")))
        XCTAssertFalse(AssetImportService.isDCPSubtitleXML(folder.appendingPathComponent("ASSETMAP")))
    }

    func testInteropSubtitlesArriveAsATrackWithTheirCues() throws {
        let model = AlphaDCPModel()
        model.newProject()
        model.pendingNewProjectAssets = [folder]
        model.createProject(title: "Test", profile: .interop, fps: 24)

        let store = try XCTUnwrap(model.store)
        XCTAssertEqual(store.project.subtitleSources.count, 1, "the subtitles came with the package")
        let source = try XCTUnwrap(store.project.subtitleSources.first)
        XCTAssertEqual(store.track(for: source.id)?.subtitles.count, 2)
        XCTAssertFalse(store.project.assetPool.assets.contains { $0.kind == .subtitle },
                       "no 0-frame XML row in the bin")
    }
}
