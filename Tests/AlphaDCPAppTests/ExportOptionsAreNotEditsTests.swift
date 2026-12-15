import XCTest
import SwiftUI
import AppKit
import AlphaSubCore
import AlphaSubDCPRead
import AlphaSubDCPWrite
import AlphaDCPKit
@testable import AlphaDCPApp

/// What the Export window offers per export — Copy or Rewrap, sign, validate
/// — is not part of the project, so choosing it is not an edit. (Encryption
/// is: it is the project's own choice, see `ExportEncryptionChoiceTests`.)
///
/// Reported as: an imported package, nothing touched, Export, "Rewrap MXF",
/// and the app asks to save. The choice is the window's own state and no
/// write to the project follows from it; these drive the real control in the
/// real window to keep it that way.
@MainActor
final class ExportOptionsAreNotEditsTests: XCTestCase {

    private func importedModel(title: String) throws -> AlphaDCPModel {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("alphadcp-exportoptions-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }

        var track = Track(name: "FR", language: "fr")
        track.frameRate = .fps24
        track.subtitles = [Subtitle(startTime: Timecode.fromSeconds(1, frameRate: .fps24),
                                    endTime: Timecode.fromSeconds(3, frameRate: .fps24),
                                    textBlocks: [TextBlock(plainText: "Bonjour")])]
        let request = DCPPackageWriter.Request(
            packageName: title, contentKind: "feature",
            reels: [DCPPackageWriter.ReelSubtitles(track: track)],
            frameRate: .fps24)
        let package = try DCPPackageWriter.write(request, into: directory).packageURL
        let model = AlphaDCPModel()
        XCTAssertTrue(model.importDCP(at: package))
        // A picture on the reel, as a package with essence has: without one
        // there is nothing to copy or rewrap and the choice is not offered.
        // Put there behind the model's back — this is the fixture, not an edit.
        let store = try XCTUnwrap(model.store)
        var compositions = store.project.compositions
        XCTAssertFalse(compositions.isEmpty)
        compositions[0].reels[0].picture = DCPAssetRef(
            uuid: UUID(), kind: .picture, editRateNum: 24, editRateDen: 1,
            intrinsicDuration: 240, entryPoint: 0, duration: 240)
        store.replaceCompositions(compositions)
        XCTAssertFalse(model.isDirty)
        return model
    }

    private func segmentedControls(in view: NSView) -> [NSSegmentedControl] {
        (view as? NSSegmentedControl).map { [$0] } ?? []
            + view.subviews.flatMap(segmentedControls(in:))
    }

    private func check(title: String, encrypting: Bool = false,
                       file: StaticString = #filePath, line: UInt = #line) throws {
        let model = try importedModel(title: title)
        // Encryption is the project's choice now, not a remembered window
        // default: set behind the model's back, as a project saved with it
        // would open — this is the fixture, not an edit.
        if encrypting {
            model.store?.updatePackaging { $0.encrypt = true }
        }
        let document = try XCTUnwrap(model.document)
        let before = try XCTUnwrap(model.store?.project)

        let size = CGSize(width: 900, height: 1600)
        let host = NSHostingView(rootView: ExportWindow(document: document)
            .frame(width: size.width, height: size.height))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        defer { window.close() }

        XCTAssertFalse(model.isDirty, "opening the Export window is not an edit", file: file, line: line)
        XCTAssertEqual(model.store?.project, before, file: file, line: line)

        let media = segmentedControls(in: host).first { control in
            control.segmentCount == 2 && (0..<2).contains { control.label(forSegment: $0) == "Rewrap MXF" }
        }
        let picker = try XCTUnwrap(media, "the Copy / Rewrap choice is on screen", file: file, line: line)
        picker.selectedSegment = 1
        _ = picker.sendAction(picker.action, to: picker.target)
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))

        XCTAssertEqual(picker.selectedSegment, 1, file: file, line: line)
        XCTAssertFalse(model.isDirty, "Rewrap is this export's, not the project's", file: file, line: line)
        XCTAssertEqual(model.store?.project, before, file: file, line: line)
    }

    func testChoosingRewrapLeavesAnUntouchedImportClean() throws {
        try check(title: "Untouched_FTR_F_FR-FR_BE_51_2K_CBF_20261110_CBF_IOP_OV")
    }

    /// A project marked for encryption is rewrapped whatever the picker said,
    /// and pressing Rewrap on it is still not an edit.
    func testChoosingRewrapOnAnEncryptedProjectLeavesItClean() throws {
        try check(title: "Untouched_FTR_F_FR-FR_BE_51_2K_CBF_20261110_CBF_SMPTE_OV", encrypting: true)
    }

    /// The name states a content version the CPL does not carry.
    func testChoosingRewrapWithAVersionedNameLeavesItClean() throws {
        try check(title: "Untouched_FTR-2_F_FR-FR_BE_51_2K_CBF_20261110_CBF_IOP_OV")
    }
}
