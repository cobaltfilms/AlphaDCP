import XCTest
import AVFoundation
@testable import AlphaDCPApp
import AlphaDCPKit
import AlphaSubCore
import AlphaSubDCPRead
import AlphaSubDCPWrite

/// The player follows a timeline edit that changes what the composition
/// plays: a leader cut off and deleted, the sound slid under the picture.
@MainActor
final class ReelEditFollowTests: XCTestCase {

    private var scratch: URL!
    private var compositions: [DCPComposition] = []

    override func setUpWithError() throws {
        try XCTSkipIf(FFTool.ffmpeg == nil || FFTool.ffprobe == nil, "ffmpeg not installed")
        scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("reel-edit-follow-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        for c in compositions { try? FileManager.default.removeItem(at: DCPMediaExtractor.cacheDirectory(for: c)) }
        if let scratch { try? FileManager.default.removeItem(at: scratch) }
    }

    /// One reel of 480 frames over a sound file of the same length. The
    /// picture file is never written; the sound is the clock the test reads.
    private func composition() throws -> DCPComposition {
        let soundURL = scratch.appendingPathComponent("\(UUID().uuidString)_snd.mxf")
        _ = try SMPTEMXFWriter.writeSilence(channels: 6, editRateNum: 24, durationFrames: 480,
                                            interOpLabels: false, assetUUID: UUID(), to: soundURL)
        let picture = DCPAssetRef(kind: .picture, editRateNum: 24, intrinsicDuration: 480, duration: 480,
                                  filePath: scratch.appendingPathComponent("\(UUID().uuidString)_pic.mxf").path)
        let reel = DCPReel(picture: picture,
                           sound: DCPAssetRef(kind: .sound, editRateNum: 24, intrinsicDuration: 480,
                                              duration: 480, filePath: soundURL.path))
        let c = DCPComposition(standard: .smpte, title: "CPL", reels: [reel])
        compositions.append(c)
        return c
    }

    private func waitFor(_ condition: () -> Bool, timeout: TimeInterval = 60) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { return XCTFail("timed out") }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private func opened(_ composition: DCPComposition) async throws -> AlphaDCPModel {
        let model = AlphaDCPModel()
        model.store = DCPProjectStore(project: DCPProject(title: "t", compositions: [composition]))
        model.selectedCompositionID = composition.uuid
        model.startDCPPlayback(composition: composition, contentKeys: [:])
        try await waitFor { !model.isSoundPending }
        try await waitFor { model.playbackEngine.isVideoLoaded }
        return model
    }

    /// ⌘B at 48 frames, then ⌫ on the first reel: the leader is gone from the
    /// project, and from the player — which, given only the new timebase,
    /// went on playing the 20 seconds it had opened.
    func testADeletedLeaderIsGoneFromThePlayerToo() async throws {
        let composition = try composition()
        let model = try await opened(composition)
        defer { model.stopDCPPlayback() }
        XCTAssertEqual(model.playbackEngine.duration, 20, accuracy: 0.05)

        let store = try XCTUnwrap(model.store)
        XCTAssertNil(store.cutReel(atCompositionOffset: 48, of: composition.uuid))
        XCTAssertNotNil(store.deleteReels([0], of: composition.uuid))
        XCTAssertEqual(store.project.composition(composition.uuid)?.reels.count, 1)

        // What the timeline did before — the project marked changed and the
        // new timebase, nothing more: the player still holds what it opened.
        model.markDirty()
        model.syncPlaybackTimebase(boundaries: [(start: 0, end: 18, index: 0)])
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(model.playbackEngine.duration, 20, accuracy: 0.05,
                       "the timebase alone does not reload the player")

        model.followReelEdit(of: composition.uuid)
        XCTAssertTrue(model.isDirty)
        try await waitFor { !model.isSoundPending }
        try await waitFor { abs(model.playbackEngine.duration - 18) < 0.05 }
        XCTAssertEqual(model.playbackEngine.duration, 18, accuracy: 0.05, "the 2 seconds of leader are gone")
        XCTAssertEqual(model.playingCompositionID, composition.uuid)
    }

    /// Once the leader is deleted its frames are room for the sound: slid two
    /// frames later, the sound is loaded again from its new starting point.
    func testASlidSoundIsLoadedAgain() async throws {
        let composition = try composition()
        let model = try await opened(composition)
        defer { model.stopDCPPlayback() }
        let store = try XCTUnwrap(model.store)
        XCTAssertNil(store.cutReel(atCompositionOffset: 48, of: composition.uuid))
        XCTAssertNotNil(store.deleteReels([0], of: composition.uuid))
        model.followReelEdit(of: composition.uuid)
        try await waitFor { !model.isSoundPending }
        let before = PlaybackMedia(try XCTUnwrap(store.project.composition(composition.uuid)))

        let report = try XCTUnwrap(store.slipSound(later: 2, reels: nil, of: composition.uuid))
        XCTAssertEqual(report.applied, 2)
        let after = PlaybackMedia(try XCTUnwrap(store.project.composition(composition.uuid)))
        XCTAssertNotEqual(before, after, "the player tells a slid sound from the one it holds")
        XCTAssertEqual(store.project.composition(composition.uuid)?.reels.first?.sound?.entryPoint, 46)

        model.followReelEdit(of: composition.uuid)
        XCTAssertTrue(model.isSoundPending, "a new load: the sound is read again from its new start")
        try await waitFor { !model.isSoundPending }
        XCTAssertEqual(model.playbackEngine.duration, 18, accuracy: 0.05)
    }
}
