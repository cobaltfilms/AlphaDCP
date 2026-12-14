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
