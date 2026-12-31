import XCTest
import AlphaSubDCPRead
@testable import AlphaDCPKit

/// A linked video or sound file that is gone, or cannot be opened, stops the
/// export before a folder is asked for. It used to be found when its reel's
/// turn came: on 2026-12-30 reel 1 was encoded in full, then the job failed
/// on reel 2 — on a feature, a long wait for a refusal that could come first.
final class ExportBlockersTests: XCTestCase {

    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("ExportBlockersTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    /// A file that is there (its content is whatever `opens` says of it).
    private func file(_ name: String) throws -> String {
        let url = folder.appendingPathComponent(name)
        try Data("x".utf8).write(to: url)
        return url.path
    }

    private func picture(_ name: String, at path: String) -> DCPPictureSource {
        DCPPictureSource(name: name, path: path, sourceWidth: 1920, sourceHeight: 1080,
                         sourceFrameRate: 24, durationSeconds: 20,
                         container: .k2, aspect: .flat, colorSpace: .rec709, adaptation: .bradford,
                         rateHandling: .conform, crop: nil)
    }

    private func sound(_ name: String, from paths: [String]) -> DCPSoundSource {
        var assignments: [Int: DCPChannelAssignment] = [:]
        for (index, path) in paths.enumerated() {
            assignments[index + 1] = DCPChannelAssignment(sourcePath: path, channelInFile: 1,
                                                          sourceDurationSeconds: 20)
        }
        return DCPSoundSource(name: name, routing: DCPAudioRouting(soundfieldGroup: .fiveOne,
                                                                   assignments: assignments),
                              durationSeconds: 20)
    }

    /// One reel per pair, each playing its picture and its sound.
    private func project(_ pairs: [(DCPPictureSource?, DCPSoundSource?)]) -> (DCPProject, DCPComposition) {
        var reels: [DCPReel] = []
        for (picture, sound) in pairs {
            var reel = DCPReel(uuid: UUID())
            reel.picture = picture?.assetRef(editRateNum: 24, editRateDen: 1, reelDuration: 0)
            reel.sound = sound?.assetRef(editRateNum: 24, editRateDen: 1, reelDuration: 0)
            reels.append(reel)
        }
        let composition = DCPComposition(uuid: UUID(), standard: .smpte, title: "Film",
                                         editRateNum: 24, editRateDen: 1, reels: reels)
        let project = DCPProject(title: "Film", compositions: [composition],
                                 soundSources: pairs.compactMap(\.1), pictureSources: pairs.compactMap(\.0))
        return (project, composition)
    }

    private func blockers(_ project: DCPProject, _ composition: DCPComposition,
                          unreadable: Set<String> = []) -> [String] {
        DCPSourceMaterializer.blockers(for: [composition], in: project,
                                       opens: { !unreadable.contains($0.lastPathComponent) })
    }

    func testEverythingOnDiskStopsNothing() throws {
        let video = try file("reel1.mov")
        let (project, composition) = project([(picture("Reel 1", at: video), sound("Mix", from: [video]))])
        XCTAssertEqual(blockers(project, composition), [])
    }

    /// The case of the checks: the second reel's video had been moved away.
    func testAVideoThatIsGoneIsSaidWithItsReel() throws {
        let first = try file("reel1.mov")
        let gone = folder.appendingPathComponent("reel2.mov").path
        let (project, composition) = project([(picture("Reel 1", at: first), nil),
                                              (picture("Reel 2", at: gone), nil)])
        let found = blockers(project, composition)
        XCTAssertEqual(found.count, 1)
        XCTAssertEqual(found.first,
                       DCPSourceMaterializer.MaterializeError.missingFile(reel: 2, name: "Reel 2").localizedDescription)
    }

    func testAFileThatIsThereAndIsNoVideoIsSaid() throws {
        let broken = try file("broken.mov")
        let (project, composition) = project([(picture("Broken", at: broken), nil)])
        let found = blockers(project, composition, unreadable: ["broken.mov"])
        XCTAssertEqual(found, [DCPSourceMaterializer.MaterializeError
            .unreadablePicture(reel: 1, name: "Broken").localizedDescription])
        XCTAssertTrue(found[0].contains("Broken"), found[0])
    }

    /// Really asked of AVFoundation, with no stand-in: bytes that are no
    /// video are refused, where only the file's presence used to be looked at.
    func testBytesThatAreNoVideoCannotBeOpened() throws {
        let junk = URL(fileURLWithPath: try file("junk.mov"))
        XCTAssertFalse(DCPSourceMaterializer.canOpenVideo(junk))
        let (project, composition) = project([(picture("Junk", at: junk.path), nil)])
        XCTAssertEqual(DCPSourceMaterializer.blockers(for: [composition], in: project).count, 1)
    }

    func testASoundFileThatIsGoneIsSaidOncePerFile() throws {
        let video = try file("picture.mov")
        let left = try file("L.wav")
        let goneRight = folder.appendingPathComponent("R.wav").path
        let mix = sound("Stems", from: [left, goneRight])
        // The same source on two reels: one line, at the first reel.
        let (project, composition) = project([(picture("Picture", at: video), mix), (nil, mix)])
        let found = blockers(project, composition)
        XCTAssertEqual(found, [DCPSourceMaterializer.MaterializeError
            .missingSoundFile(reel: 1, name: "R.wav").localizedDescription])
    }

    /// A video that carries both the picture and the sound of a reel is one
    /// file: said once, as the picture.
    func testAVideoWithItsOwnSoundIsOneLine() throws {
        let gone = folder.appendingPathComponent("master.mov").path
        let (project, composition) = project([(picture("Master", at: gone), sound("Master", from: [gone, gone]))])
        XCTAssertEqual(blockers(project, composition).count, 1)
    }

    func testAReelNamingASourceTheProjectNoLongerHasIsSaid() throws {
        let video = try file("reel1.mov")
        var (project, composition) = project([(picture("Reel 1", at: video), sound("Mix", from: [video]))])
        project.soundSources = []
        let found = blockers(project, composition)
        XCTAssertEqual(found, [DCPSourceMaterializer.MaterializeError.missingSource(reel: 1).localizedDescription])
        _ = composition
    }

    func testAPictureNamingASourceTheProjectNoLongerHasIsSaidAsAPicture() throws {
        let video = try file("reel1.mov")
        var (project, composition) = project([(picture("Reel 1", at: video), nil)])
        project.pictureSources = []
        let found = blockers(project, composition)
        XCTAssertEqual(found, [DCPSourceMaterializer.MaterializeError
            .missingPictureSource(reel: 1).localizedDescription])
        XCTAssertTrue(found[0].contains("picture"), found[0])
        _ = composition
    }

    /// The writer fills a channel the layout does not use, and a channel
    /// set to silence, with silence — whatever file is still stored there.
    /// Such a file being gone stops nothing.
    func testAFileTheWriterWouldNotReadStopsNothing() throws {
        let video = try file("picture.mov")
        let left = try file("L.wav"), right = try file("R.wav")
        let gone = folder.appendingPathComponent("old_Ls.wav").path
        var routing = DCPAudioRouting(soundfieldGroup: .stereo, assignments: [
            1: DCPChannelAssignment(sourcePath: left, sourceDurationSeconds: 20),
            2: DCPChannelAssignment(sourcePath: right, sourceDurationSeconds: 20),
            // Left over from when the layout was 5.1.
            5: DCPChannelAssignment(sourcePath: gone, sourceDurationSeconds: 20),
        ])
        var (project, composition) = project([(picture("Picture", at: video),
                                               DCPSoundSource(name: "Mix", routing: routing, durationSeconds: 20))])
        XCTAssertEqual(blockers(project, composition), [])

        // The same file on a channel the layout does use is read, and said.
        routing.soundfieldGroup = .fiveOne
        (project, composition) = self.project([(picture("Picture", at: video),
                                                DCPSoundSource(name: "Mix", routing: routing, durationSeconds: 20))])
        XCTAssertEqual(blockers(project, composition).count, 1)

        // Set to silence, it is not read any more.
        routing.assignments[5] = DCPChannelAssignment(sourcePath: gone, isSilence: true)
        (project, composition) = self.project([(picture("Picture", at: video),
                                                DCPSoundSource(name: "Mix", routing: routing, durationSeconds: 20))])
        XCTAssertEqual(blockers(project, composition), [])
    }

    /// A video that reads well as reel 1's sound is still opened as reel
    /// 2's picture.
    func testAFileHeardOnOneReelIsStillOpenedAsThePictureOfAnother() throws {
        let first = try file("reel1.mov")
        let second = try file("reel2.mov")
        let (project, composition) = project([(picture("Reel 1", at: first), sound("Mix", from: [second])),
                                              (picture("Reel 2", at: second), nil)])
        XCTAssertEqual(blockers(project, composition, unreadable: ["reel2.mov"]),
                       [DCPSourceMaterializer.MaterializeError
                        .unreadablePicture(reel: 2, name: "Reel 2").localizedDescription])
    }

    // MARK: Asked from the main thread

    /// A file on a share that has gone away answers after minutes. The
    /// window waits a few seconds and no longer; no answer is no refusal.
    func testAnAnswerThatDoesNotComeInTimeStopsNothing() throws {
        let slow = try file("slow.mov")
        let (project, composition) = project([(picture("Slow", at: slow), nil)])
        let started = Date()
        let found = DCPSourceMaterializer.blockers(for: [composition], in: project, within: 0.1,
                                                   opens: { _ in Thread.sleep(forTimeInterval: 1.5); return false })
        XCTAssertEqual(found, [])
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.0, "it did not wait for the file")
    }

    func testAnAnswerInTimeIsTheAnswer() throws {
        let broken = try file("broken.mov")
        let (project, composition) = project([(picture("Broken", at: broken), nil)])
        let found = DCPSourceMaterializer.blockers(for: [composition], in: project, within: 5,
                                                   opens: { _ in false })
        XCTAssertEqual(found, [DCPSourceMaterializer.MaterializeError
            .unreadablePicture(reel: 1, name: "Broken").localizedDescription])
    }

    /// A reel that plays a track file already made reads no source.
    func testReelsWithoutLinkedSourcesAreNotLookedAt() {
        var reel = DCPReel(uuid: UUID())
        reel.picture = DCPAssetRef(uuid: UUID(), kind: .picture, editRateNum: 24, editRateDen: 1,
                                   intrinsicDuration: 48, entryPoint: 0, duration: 48)
        let composition = DCPComposition(uuid: UUID(), standard: .smpte, title: "Film",
                                         editRateNum: 24, editRateDen: 1, reels: [reel])
        let project = DCPProject(title: "Film", compositions: [composition])
        XCTAssertEqual(DCPSourceMaterializer.blockers(for: [composition], in: project), [])
    }
}
