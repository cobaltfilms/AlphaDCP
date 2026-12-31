import XCTest
import AlphaSubCore
import AlphaSubDCPRead
import AlphaSubDCPWrite
import AlphaDCPKit
@testable import AlphaDCPApp

/// An imported package is not an edited project.
///
/// Importing marked the project edited, so everything that replaces a project
/// — a file dropped on Home, Open, New, Quit — asked "Save the changes?" about
/// a package nobody had touched. It was reported after a cancelled export, but
/// the export had nothing to do with it: the question came after any import.
@MainActor
final class ImportIsNotAnEditTests: XCTestCase {

    /// A small subtitle-only InterOp package, written by the real writer and
    /// complete in itself (no picture or sound to go looking for in an OV,
    /// which would stop the import on a question).
    private func makePackage() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("alphadcp-import-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }

        var track = Track(name: "FR", language: "fr")
        track.frameRate = .fps24
        track.subtitles = [Subtitle(startTime: Timecode.fromSeconds(1, frameRate: .fps24),
                                    endTime: Timecode.fromSeconds(3, frameRate: .fps24),
                                    textBlocks: [TextBlock(plainText: "Bonjour")])]
        let request = DCPPackageWriter.Request(
            packageName: "Untouched_SHR_F_FR-FR_BE_51_2K_CBF_20261110_CBF_IOP_OV",
            contentKind: "short",
            reels: [DCPPackageWriter.ReelSubtitles(track: track)],
            frameRate: .fps24)
        return try DCPPackageWriter.write(request, into: directory).packageURL
    }

    private func importedModel() throws -> AlphaDCPModel {
        let model = AlphaDCPModel()
        XCTAssertTrue(model.importDCP(at: try makePackage()))
        XCTAssertNotNil(model.store?.project.sourcePackagePath)
        return model
    }

    func testAnImportedPackageHasNothingToSave() throws {
        let model = try importedModel()
        XCTAssertFalse(model.isDirty, "the project is the package, read — reading it again loses nothing")
        XCTAssertNil(model.fileURL, "Save still asks where: the package folder is never the save location")
        XCTAssertFalse(model.windowTitle.hasSuffix("— Edited"))
        // Not pristine either: a file dropped on its window is an asset for
        // it, not the welcome-screen question.
        XCTAssertFalse(model.projectIsPristine)
        // Asked only because the answer is known: were the project dirty this
        // would put up a modal alert and the test would never return.
        XCTAssertTrue(model.confirmReplacingProject())
    }

    /// Queueing an export, cancelling it and watching it end touches the queue
    /// and nothing else. The project is the same value before and after.
    func testACancelledExportOfAnUntouchedImportLeavesItClean() async throws {
        let model = try importedModel()
        let before = try XCTUnwrap(model.store?.project)
        let started = DispatchSemaphore(value: 0)
        let output = FileManager.default.temporaryDirectory
            .appendingPathComponent("alphadcp-never-written-\(UUID().uuidString)")

        model.jobs.enqueueDCP(title: "DCP", detail: "", outputURL: output,
                              cancellableWrite: { _, cancellation in
                                  started.signal()
                                  while !cancellation.isCancelled { Thread.sleep(forTimeInterval: 0.005) }
                                  try cancellation.check()
                                  return [output]
                              })
        await Task.detached { started.wait() }.value
        model.jobs.cancel(model.jobs.jobs[0].id)
        let deadline = Date().addingTimeInterval(10)
        while model.jobs.jobs[0].state != .cancelled, Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }

        XCTAssertEqual(model.jobs.jobs[0].state, .cancelled)
        XCTAssertFalse(model.isDirty)
        XCTAssertEqual(model.store?.project, before)
        XCTAssertTrue(model.confirmReplacingProject())
    }

    /// The export window shows a data rate before any is chosen: the default
    /// of the project's pictures. Showing it, or the field giving back the
    /// value it was showing, is not a choice and not an edit; another value is.
    func testTheDataRateShownIsNotARateChosen() throws {
        let model = try importedModel()
        let document = try XCTUnwrap(model.document)
        let shown = document.pictureBitRateMbps
        XCTAssertEqual(shown, 110, "a project made now, with no 4K picture")

        document.pictureBitRateMbps = shown
        XCTAssertNil(document.store.project.packaging.pictureBitRateMbps)
        XCTAssertFalse(model.isDirty)

        document.pictureBitRateMbps = 180
        XCTAssertEqual(document.store.project.packaging.pictureBitRateMbps, 180)
        XCTAssertEqual(document.pictureBitRateMbps, 180)
        XCTAssertTrue(model.isDirty)
    }

    /// A rate the operator typed is chosen even when it is the one that was
    /// showing, and Reset to Default takes it back (Paul, 2026-12-30).
    func testTypingTheRateOnShowChoosesItAndResetToDefaultTakesItBack() throws {
        let model = try importedModel()
        let document = try XCTUnwrap(model.document)
        XCTAssertFalse(document.pictureBitRateIsChosen)

        document.choosePictureBitRate(document.pictureBitRateMbps)
        XCTAssertEqual(document.store.project.packaging.pictureBitRateMbps, 110)
        XCTAssertTrue(document.pictureBitRateIsChosen)
        XCTAssertTrue(model.isDirty)
        XCTAssertEqual(document.store.project.packaging.pictureMbps(for: .k4), 110, "set here, it is every picture's")

        document.choosePictureBitRate(900)
        XCTAssertEqual(document.store.project.packaging.pictureBitRateMbps, 250, "held at DCI's ceiling")

        document.resetPictureBitRate()
        XCTAssertNil(document.store.project.packaging.pictureBitRateMbps)
        XCTAssertFalse(document.pictureBitRateIsChosen)
        XCTAssertEqual(document.pictureBitRateMbps, 110)
        XCTAssertEqual(document.store.project.packaging.pictureMbps(for: .k4), 245)
    }

    /// The field of the export window: what it takes as a rate typed. Seen
    /// on screen on 2026-12-30 — a rate typed and left in the field showed
    /// 180 while the project stayed at 110, because nothing takes the cursor
    /// out of a field before Export is pressed. So each number is chosen as
    /// it is typed, and typing the value that was showing goes through
    /// other numbers and ends chosen.
    func testWhatTheDataRateFieldTakesAsTyped() throws {
        XCTAssertNil(PictureBitRateField.rateTyped("110", whileShowing: 110), "the text the field shows by itself")
        XCTAssertNil(PictureBitRateField.rateTyped("", whileShowing: 110))
        XCTAssertNil(PictureBitRateField.rateTyped("fast", whileShowing: 110))
        XCTAssertNil(PictureBitRateField.rateTyped("0", whileShowing: 110))
        XCTAssertNil(PictureBitRateField.rateTyped("-5", whileShowing: 110))
        XCTAssertEqual(PictureBitRateField.rateTyped(" 180 ", whileShowing: 110), 180)
        XCTAssertEqual(PictureBitRateField.rateTyped("900", whileShowing: 110), 900, "the document holds it at 250")

        // "110" typed over the 110 on show, key by key.
        let model = try importedModel()
        let document = try XCTUnwrap(model.document)
        for text in ["1", "11", "110"] {
            if let rate = PictureBitRateField.rateTyped(text, whileShowing: document.pictureBitRateMbps) {
                document.choosePictureBitRate(rate)
            }
        }
        XCTAssertEqual(document.store.project.packaging.pictureBitRateMbps, 110)
        XCTAssertTrue(document.pictureBitRateIsChosen)
    }

    /// What the operator changes still counts — including a setting made in
    /// the export window that is stored in the project, which is how those
    /// reach the model (`AlphaDCPDocument.markDirty` and its setters).
    func testAnEditToAnImportedPackageIsStillAnEdit() throws {
        let model = try importedModel()
        let document = try XCTUnwrap(model.document)

        document.pictureBitRateMbps = 120
        XCTAssertTrue(model.isDirty, "the export window's data rate is saved with the project")

        let again = try importedModel()
        let other = try XCTUnwrap(again.document)
        other.store.updateCPLMetadata { $0.versionNumber = 2 }
        other.markDirty()
        XCTAssertTrue(again.isDirty)
        XCTAssertTrue(again.windowTitle.hasSuffix("— Edited"))
    }
}
