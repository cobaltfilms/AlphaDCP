import XCTest
import AlphaSubCore
import AlphaSubDCPNaming
import AlphaSubDCPRead
import AlphaSubDCPWrite
import AlphaDCPKit
@testable import AlphaDCPApp

/// What the export window does with a destination that already holds a
/// folder of the package's name, and with an imported package's own subtitle.
@MainActor
final class ExportDestinationTests: XCTestCase {

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("alphadcp-destination-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    // MARK: The queue's reservations

    /// A queued export's folders are not on disk yet. The queue is the only
    /// thing that knows they are spoken for.
    func testFoldersOfWaitingAndRunningJobsAreReserved() async throws {
        let directory = try makeDirectory()
        let elsewhere = try makeDirectory()
        let queue = DCPJobQueue()
        let release = DispatchSemaphore(value: 0)

        queue.enqueueDCP(title: "Running", detail: "",
                         outputURL: directory.appendingPathComponent("Film_VF-1"),
                         outputURLs: [directory.appendingPathComponent("Film_VF-1"),
                                      directory.appendingPathComponent("Film_VF-2")],
                         cancellableWrite: { _, _ in
                             release.wait()
                             return []
                         })
        queue.enqueueDCP(title: "Waiting", detail: "",
                         outputURL: directory.appendingPathComponent("Other"),
                         cancellableWrite: { _, _ in [] })
        queue.enqueueDCP(title: "Elsewhere", detail: "",
                         outputURL: elsewhere.appendingPathComponent("Film_VF-1"),
                         cancellableWrite: { _, _ in [] })

        XCTAssertEqual(queue.reservedFolderNames(in: directory), ["Film_VF-1", "Film_VF-2", "Other"])
        XCTAssertEqual(queue.reservedFolderNames(in: elsewhere), ["Film_VF-1"])

        // A second export of the same package, queued behind the first.
        let again = DCPExportDestination.resolve(
            names: ["Film_VF-1"], in: directory,
            reserved: queue.reservedFolderNames(in: directory))
        XCTAssertEqual(again.names, ["Film_VF-1 2"])

        release.signal()
        let deadline = Date().addingTimeInterval(10)
        while !queue.jobs.allSatisfy(\.isTerminal), Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(queue.reservedFolderNames(in: directory).isEmpty,
                      "a finished job reserves nothing — the disk answers from here on")
    }

    /// The point of asking first: under its new name the job makes its own
    /// folder, so a cancel removes all of it and the existing package is
    /// exactly as it was.
    func testACancelledExportBesideAnExistingPackageLeavesOnlyThatPackage() async throws {
        let directory = try makeDirectory()
        let theirs = directory.appendingPathComponent("Film")
        try FileManager.default.createDirectory(at: theirs, withIntermediateDirectories: true)
        try Data("essence".utf8).write(to: theirs.appendingPathComponent("picture.mxf"))

        let resolution = DCPExportDestination.resolve(names: ["Film"], in: directory)
        XCTAssertEqual(resolution.names, ["Film 2"])
        let ours = directory.appendingPathComponent(resolution.names[0])

        let queue = DCPJobQueue()
        let started = DispatchSemaphore(value: 0)
        queue.enqueueDCP(title: "DCP", detail: "", outputURL: ours,
                         cancellableWrite: { _, cancellation in
                             XCTAssertTrue(cancellation.claimFolder(at: ours))
                             try Data(count: 1 << 16).write(to: ours.appendingPathComponent("partial_video.mxf"))
                             started.signal()
                             while !cancellation.isCancelled { Thread.sleep(forTimeInterval: 0.005) }
                             try cancellation.check()
                             return [ours]
                         })
        await Task.detached { started.wait() }.value
        queue.cancel(queue.jobs[0].id)
        let deadline = Date().addingTimeInterval(10)
        while queue.jobs[0].state != .cancelled, Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }

        XCTAssertEqual(queue.jobs[0].state, .cancelled)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["Film"])
        XCTAssertEqual(try Data(contentsOf: theirs.appendingPathComponent("picture.mxf")), Data("essence".utf8))
    }

    /// An empty folder of the package's name is written into as it stands —
    /// no question, no new name — and the job that does so answers for what
    /// it puts there: cancelled, the folder is empty again and still there.
    func testACancelledExportIntoAnEmptyFolderLeavesItEmpty() async throws {
        let directory = try makeDirectory()
        let folder = directory.appendingPathComponent("Film")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let resolution = DCPExportDestination.resolve(names: ["Film"], in: directory)
        XCTAssertEqual(resolution.names, ["Film"])
        XCTAssertTrue(resolution.renames.isEmpty)

        let queue = DCPJobQueue()
        let started = DispatchSemaphore(value: 0)
        queue.enqueueDCP(title: "DCP", detail: "", outputURL: folder,
                         cancellableWrite: { _, cancellation in
                             XCTAssertTrue(cancellation.claimFolder(at: folder),
                                           "whatever the destination check lets through, the job can answer for")
                             try Data(count: 1 << 16).write(to: folder.appendingPathComponent("partial_video.mxf"))
                             started.signal()
                             while !cancellation.isCancelled { Thread.sleep(forTimeInterval: 0.005) }
                             try cancellation.check()
                             return [folder]
                         })
        await Task.detached { started.wait() }.value
        queue.cancel(queue.jobs[0].id)
        let deadline = Date().addingTimeInterval(10)
        while queue.jobs[0].state != .cancelled, Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }

        XCTAssertEqual(queue.jobs[0].state, .cancelled)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["Film"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
    }

    // MARK: What the alert says

    func testTheAlertNamesTheFolderAndEveryNewName() throws {
        let directory = URL(fileURLWithPath: "/Volumes/External/Exports")
        let renames: [DCPExportDestination.Rename] = [
            .init(original: "Film_VF-1", replacement: "Film_VF-1 2", existsOnDisk: true),
            .init(original: "Film_VF-2", replacement: "Film_VF-2 2", existsOnDisk: false),
        ]
        let onDisk = ExportDestinationAlert.messageText(for: renames[0], in: directory)
        XCTAssertTrue(onDisk.contains("Film_VF-1"))
        XCTAssertTrue(onDisk.contains("Exports"))
        let queued = ExportDestinationAlert.messageText(for: renames[1], in: directory)
        XCTAssertNotEqual(onDisk.replacingOccurrences(of: "Film_VF-1", with: "Film_VF-2"), queued,
                          "a folder that is there and one a queued export will make are not the same statement")
        let detail = ExportDestinationAlert.informativeText(for: renames)
        XCTAssertTrue(detail.contains("Film_VF-1  →  Film_VF-1 2"))
        XCTAssertTrue(detail.contains("Film_VF-2  →  Film_VF-2 2"))
    }

    // MARK: An imported InterOp package keeps its subtitle

    /// Through the real import: the project the app builds from an InterOp
    /// package plans an export that still carries the subtitle, and the
    /// package written from that plan reads back with it.
    func testAnImportedInterOpPackageExportsWithItsSubtitle() throws {
        let directory = try makeDirectory()
        var track = Track(name: "EN", language: "en")
        track.frameRate = .fps24
        track.subtitles = [Subtitle(startTime: Timecode.fromSeconds(1, frameRate: .fps24),
                                    endTime: Timecode.fromSeconds(3, frameRate: .fps24),
                                    textBlocks: [TextBlock(plainText: "Can you hear the sea?")])]
        let name = "QuietSea_SHR_S_EN-EN_BE_51_2K_CBT_20261106_CBT_IOP_OV"
        let source = try DCPPackageWriter.write(
            DCPPackageWriter.Request(packageName: name, contentKind: "short",
                                     reels: [DCPPackageWriter.ReelSubtitles(track: track)],
                                     frameRate: .fps24),
            into: directory.appendingPathComponent("source")).packageURL

        let model = AlphaDCPModel()
        XCTAssertTrue(model.importDCP(at: source))
        let store = try XCTUnwrap(model.store)
        XCTAssertEqual(store.project.standard, .interop)
        let reel = try XCTUnwrap(store.project.compositions.first?.reels.first)
        XCTAssertNil(reel.subtitle?.sourceTrackID, "the reel still names the package's file")
        guard case .importedTrack(_, _, let converted) = DCPReelSubtitleCarriage.decide(
            reel: reel, of: store.project.compositions[0], in: store.project,
            standard: .interop, loadedTrackIDs: Set(store.allTracks().keys)) else {
            return XCTFail("the imported subtitle must be carried")
        }
        XCTAssertFalse(converted)

        guard case .success(let plan) = DCPExportPlanner.plan(
            project: store.project, tracks: store.allTracks(), packageName: name) else {
            return XCTFail("no plan")
        }
        XCTAssertTrue(plan.blockers.isEmpty, "\(plan.blockers)")
        let written = try DCPPackageWriter.write(plan.request, into: directory.appendingPathComponent("export"))
        XCTAssertFalse(written.warnings.contains { $0.contains("skipped") }, "\(written.warnings)")
        let back = try DCPPackageReader.read(packageURL: written.packageURL)
        XCTAssertNotNil(back.composition.reels.first?.subtitle, "the export lost its subtitle")
        XCTAssertEqual(back.tracks.first?.subtitles.map(\.plainText), ["Can you hear the sea?"])
    }
}
