import XCTest
import SwiftUI
import AppKit
import AlphaSubCore
import AlphaSubDCPRead
import AlphaSubDCPWrite
import AlphaDCPKit
@testable import AlphaDCPApp

/// "Encrypt DCP at Export" is one stored value — the project's
/// `packaging.encrypt` — whichever surface sets it: the main window's menu
/// items or the export window's toggle (GitHub issue cobaltfilms/AlphaDCP#9).
@MainActor
final class ExportEncryptionChoiceTests: XCTestCase {

    /// An imported SMPTE OV with a picture track file on its reel.
    private func importedModel() throws -> AlphaDCPModel {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("alphadcp-encryptchoice-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }

        var track = Track(name: "FR", language: "fr")
        track.frameRate = .fps24
        track.subtitles = [Subtitle(startTime: Timecode.fromSeconds(1, frameRate: .fps24),
                                    endTime: Timecode.fromSeconds(3, frameRate: .fps24),
                                    textBlocks: [TextBlock(plainText: "Bonjour")])]
        let request = DCPPackageWriter.Request(
            packageName: "Test_FTR_F_FR-FR_INT_51_2K_TST_20261214_TST_SMPTE_OV",
            contentKind: "feature",
            standard: .smpte,
            versions: [DCPPackageWriter.SubtitleVersion(
                cplName: "Test_FTR_F_FR-FR_INT_51_2K_TST_20261214_TST_SMPTE_OV",
                reels: [DCPPackageWriter.ReelSubtitles(track: track)])],
            frameRate: .fps24)
        let package = try DCPPackageWriter.write(request, into: directory).packageURL
        let model = AlphaDCPModel()
        XCTAssertTrue(model.importDCP(at: package))
        let store = try XCTUnwrap(model.store)
        var compositions = store.project.compositions
        compositions[0].reels[0].picture = DCPAssetRef(
            uuid: UUID(), kind: .picture, editRateNum: 24, editRateDen: 1,
            intrinsicDuration: 240, entryPoint: 0, duration: 240,
            filePath: directory.appendingPathComponent("picture.mxf").path)
        store.replaceCompositions(compositions)
        model.naming.packageType = "OV"
        XCTAssertFalse(model.isDirty)
        return model
    }

    func testTheMainWindowChoiceIsTheProjectsAndAnEdit() throws {
        let model = try importedModel()
        XCTAssertFalse(model.encryptsAtExport)

        model.encryptsAtExport = true
        XCTAssertEqual(model.store?.project.packaging.encrypt, true)
        XCTAssertTrue(model.isDirty, "it is saved with the project, so choosing it is an edit")
        XCTAssertTrue(try XCTUnwrap(model.document).encryptPackage,
                      "the export window reads the same value")

        model.undo()
        XCTAssertEqual(model.store?.project.packaging.encrypt, false, "and it can be undone")
        XCTAssertFalse(try XCTUnwrap(model.document).encryptPackage)
    }

    func testTheExportWindowToggleWritesTheSameValue() throws {
        let model = try importedModel()
        let document = try XCTUnwrap(model.document)
        document.encryptPackage = true
        XCTAssertTrue(model.encryptsAtExport)
        XCTAssertEqual(model.store?.project.packaging.encrypt, true)
        document.encryptPackage = false
        XCTAssertFalse(model.encryptsAtExport)
    }

    func testWhatTheMainWindowBadgesFollowsThePackageType() throws {
        let model = try importedModel()
        model.encryptsAtExport = true
        XCTAssertEqual(model.exportEncryption.coverage, .allEssence)
        let picture = try XCTUnwrap(model.store?.project.compositions[0].reels[0].picture)
        XCTAssertTrue(model.exportEncryptedItems.contains(picture))

        model.naming.packageType = "VF"
        XCTAssertEqual(model.exportEncryption.coverage, .subtitlesOnly)
        XCTAssertFalse(model.exportEncryptedItems.contains(picture),
                       "a VF's picture stays in the OV, as it is there")
    }

    // MARK: The export window shows it

    private func segmentedControls(in view: NSView) -> [NSSegmentedControl] {
        (view as? NSSegmentedControl).map { [$0] } ?? []
            + view.subviews.flatMap(segmentedControls(in:))
    }

    private func mediaPicker(for model: AlphaDCPModel) throws -> (NSSegmentedControl, NSWindow) {
        let document = try XCTUnwrap(model.document)
        let size = CGSize(width: 900, height: 1600)
        let host = NSHostingView(rootView: ExportWindow(document: document)
            .frame(width: size.width, height: size.height))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        let media = segmentedControls(in: host).first { control in
            control.segmentCount == 2 && (0..<2).contains { control.label(forSegment: $0) == "Rewrap MXF" }
        }
        return (try XCTUnwrap(media, "the Copy / Rewrap choice is on screen"), window)
    }

    /// An OV opens on Copy MXF. Encrypting it used to need Rewrap picked
    /// first, and the Encrypt switch did not exist until then; now the
    /// project's choice takes the media mode with it.
    func testEncryptingFromTheMainWindowMakesTheExportRewrap() throws {
        let model = try importedModel()

        let (clearPicker, clearWindow) = try mediaPicker(for: model)
        XCTAssertEqual(clearPicker.selectedSegment, 0, "Copy MXF by default")
        XCTAssertTrue(clearPicker.isEnabled)
        clearWindow.close()

        model.encryptsAtExport = true
        let (picker, window) = try mediaPicker(for: model)
        defer { window.close() }
        XCTAssertEqual(picker.selectedSegment, 1, "Rewrap MXF, because the package is encrypted")
        XCTAssertFalse(picker.isEnabled, "and not offered back while it is")
    }
}
