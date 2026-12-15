import XCTest
import AVFoundation
@testable import AlphaDCPApp
import AlphaDCPKit
import AlphaSubCore
import AlphaSubDCPRead
import AlphaSubDCPWrite

/// A composition with picture and no sound of its own — no sound track, or a
/// Version File whose sound is in its OV — opens on a silent transport of its
/// own length: Play, the end, steps, the shuttle and the playhead behave as
/// with a sound, and the player says there is none. A sound that cannot be
/// read is still a failure, and a composition with sound somewhere is not
/// silent.
@MainActor
final class PictureOnlyCPLTests: XCTestCase {

    private var scratch: URL!
    private var compositions: [DCPComposition] = []
    /// `AlphaDCPDocument` holds its model `unowned`.
    private var keptModel: AlphaDCPModel?

    override func setUpWithError() throws {
        try XCTSkipIf(FFTool.ffmpeg == nil || FFTool.ffprobe == nil, "ffmpeg not installed")
        scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("picture-only-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        keptModel = nil
        for c in compositions { try? FileManager.default.removeItem(at: DCPMediaExtractor.cacheDirectory(for: c)) }
        if let scratch { try? FileManager.default.removeItem(at: scratch) }
    }

    // MARK: Fixtures

    /// A picture reference. The file is never written: the sound, or the
    /// silent transport, is the clock the tests read.
    private func picture(_ frames: Int) -> DCPAssetRef {
        DCPAssetRef(kind: .picture, editRateNum: 24, intrinsicDuration: frames, duration: frames,
                    filePath: scratch.appendingPathComponent("\(UUID().uuidString)_pic.mxf").path)
    }

    private func soundFile(_ frames: Int) throws -> DCPAssetRef {
        let url = scratch.appendingPathComponent("\(UUID().uuidString)_snd.mxf")
        _ = try SMPTEMXFWriter.writeSilence(channels: 6, editRateNum: 24, durationFrames: frames,
                                            interOpLabels: false, assetUUID: UUID(), to: url)
        return DCPAssetRef(kind: .sound, editRateNum: 24, intrinsicDuration: frames, duration: frames,
                           filePath: url.path)
    }

    private func track(_ title: String, _ reels: [DCPReel]) -> DCPComposition {
        let c = DCPComposition(standard: .smpte, title: title, reels: reels)
        compositions.append(c)
        return c
    }

    private func withSound(_ title: String = "sound", frames: Int = 480) throws -> DCPComposition {
        track(title, [DCPReel(picture: picture(frames), sound: try soundFile(frames))])
    }

    private func pictureOnly(_ title: String = "picture only", frames: Int = 480) -> DCPComposition {
        track(title, [DCPReel(picture: picture(frames))])
    }

    private func model(with compositions: [DCPComposition]) -> AlphaDCPModel {
        let model = AlphaDCPModel()
        // The silence file in this test's folder, never the real one.
        model.silentTransportDirectory = scratch
        model.store = DCPProjectStore(project: DCPProject(title: "t", compositions: compositions))
        return model
    }

    private func waitFor(_ condition: () -> Bool, timeout: TimeInterval = 60) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { return XCTFail("timed out") }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private func open(_ composition: DCPComposition, in model: AlphaDCPModel) async throws {
        model.selectedCompositionID = composition.uuid
        model.startDCPPlayback(composition: composition, contentKeys: [:])
        try await waitFor { !model.isSoundPending }
        try await waitFor { model.playbackEngine.isVideoLoaded }
    }

    private func select(_ composition: DCPComposition, in model: AlphaDCPModel) {
        model.selectedCompositionID = composition.uuid
        model.followSelectedComposition()
    }

    private func settle(_ model: AlphaDCPModel, at seconds: Double) async throws {
        model.seek(to: seconds)
        try await waitFor { abs(model.playbackEngine.currentTime - seconds) < 1e-6 }
    }

    private func saysAudioFailed(_ model: AlphaDCPModel) -> Bool {
        (model.message ?? "").contains("Couldn't extract this DCP's audio")
    }

    // MARK: No sound track

    func testAPictureOnlyCPLPlaysInSilenceOnATransportOfItsOwnLength() async throws {
        let silent = pictureOnly(frames: 61)       // not a whole number of seconds
        let model = model(with: [silent])
        defer { model.stopDCPPlayback() }
        try await open(silent, in: model)

        XCTAssertEqual(model.silentTransport, .noSoundTrack)
        XCTAssertNil(model.referenceMediaURL, "no file: nothing written for it")
        XCTAssertEqual(model.playbackEngine.duration, 61.0 / 24, accuracy: 1e-9, "its own length, to the frame")
        XCTAssertFalse(saysAudioFailed(model), "not a fault")
        // The monitoring at rest: no channels, no routed output, nothing to solo.
        XCTAssertEqual(model.playbackEngine.audioChannelCount, 0)
        XCTAssertNil(model.playbackEngine.monitorOutput)
        XCTAssertNil(model.playingPackageChannels)
        XCTAssertNil(model.reextractAudio)
        XCTAssertNil(model.monitorSolo.readableChannels)
        XCTAssertNil(model.monitorSolo.packageChannels)

        model.togglePlayPause()
        XCTAssertEqual(model.playbackEngine.direction, .forward, "Play plays")
        try await waitFor { model.playbackEngine.currentTime > 0.2 }
        model.togglePlayPause()
        XCTAssertEqual(model.playbackEngine.direction, .paused)
    }

    func testItStopsOnItsLastFrameAndOnePressRestarts() async throws {
        let silent = pictureOnly(frames: 24)
        let model = model(with: [silent])
        defer { model.stopDCPPlayback() }
        try await open(silent, in: model)
        try await settle(model, at: 0.75)
        model.togglePlayPause()
        try await waitFor { model.playbackEngine.direction == .paused }
        XCTAssertGreaterThan(model.playbackEngine.currentTime, 0.9, "its end, as a sound's")
        XCTAssertEqual(model.playbackEngine.currentTimecode, Timecode.fromSeconds(23.0 / 24, frameRate: .fps24),
                       "on its last frame")
        model.togglePlayPause()
        XCTAssertEqual(model.playbackEngine.direction, .forward, "one press restarts")
        try await waitFor { model.playbackEngine.currentTime < 0.5 }
        model.pause()
    }

    func testStepsSeekAndTheShuttle() async throws {
        let silent = pictureOnly(frames: 240)
        let model = model(with: [silent])
        defer { model.stopDCPPlayback() }
        try await open(silent, in: model)
        try await settle(model, at: 100.0 / 24)
        model.stepForward()
        try await waitFor { abs(model.playbackEngine.currentTime - 101.0 / 24) < 1e-6 }
        model.stepBackward()
        try await waitFor { abs(model.playbackEngine.currentTime - 100.0 / 24) < 1e-6 }
        XCTAssertEqual(model.playbackEngine.currentTimecode, Timecode.fromSeconds(100.0 / 24, frameRate: .fps24))

        model.shuttleReverse()
        XCTAssertEqual(model.playbackEngine.direction, .reverse)
        try await waitFor { model.playbackEngine.currentTime < 100.0 / 24 - 0.1 }
        model.shuttleForward()
        XCTAssertEqual(model.playbackEngine.direction, .paused)
        model.shuttleForward(); model.shuttleForward()
        XCTAssertEqual(model.playbackEngine.direction, .forward)
        XCTAssertEqual(model.playbackEngine.rate, 2)
        model.pause()
    }

    // MARK: A Version File without its sound

    func testAVersionFileWithoutItsSoundPlaysInSilenceAndSaysWhere() async throws {
        let sound = DCPAssetRef(kind: .sound, editRateNum: 24, intrinsicDuration: 48, duration: 48)
        let vf = track("vf", [DCPReel(picture: picture(48), sound: sound)])
        let model = model(with: [vf])
        defer { model.stopDCPPlayback() }
        try await open(vf, in: model)
        XCTAssertEqual(model.silentTransport, .soundNotInThisPackage)
        XCTAssertEqual(model.playbackEngine.duration, 2, accuracy: 1e-9)
        XCTAssertFalse(saysAudioFailed(model))
        model.togglePlayPause()
        XCTAssertEqual(model.playbackEngine.direction, .forward)
        model.pause()
    }

    // MARK: Not silent

    /// A sound that is there but cannot be read is a failure, said as before,
    /// and gets no silent transport.
    func testASoundThatCannotBeReadIsStillAFailure() async throws {
        let missing = DCPAssetRef(kind: .sound, editRateNum: 24, intrinsicDuration: 48, duration: 48,
                                  filePath: scratch.appendingPathComponent("absent_snd.mxf").path)
        let broken = track("broken", [DCPReel(picture: picture(48), sound: missing)])
        let model = model(with: [broken])
        defer { model.stopDCPPlayback() }
        model.startDCPPlayback(composition: broken, contentKeys: [:])
        try await waitFor { !model.isSoundPending }
        XCTAssertNil(model.silentTransport)
        XCTAssertFalse(model.hasMountedMedia, "nothing in the transport")
        try await waitFor { self.saysAudioFailed(model) }
    }

    /// A reel without sound in a composition with sound elsewhere is padded
    /// into that sound, as before: not a silent transport.
    func testASilentReelInACompositionWithSoundIsPartOfItsSound() async throws {
        let mixed = track("mixed", [DCPReel(picture: picture(48), sound: try soundFile(48)),
                                    DCPReel(picture: picture(24))])
        let model = model(with: [mixed])
        defer { model.stopDCPPlayback() }
        try await open(mixed, in: model)
        XCTAssertNil(model.silentTransport)
        XCTAssertNotNil(model.referenceMediaURL)
        XCTAssertEqual(model.playbackEngine.duration, 3, accuracy: 1e-3)
        XCTAssertEqual(model.playbackEngine.audioChannelCount, 6)
    }

    /// Linked sound, not yet written as a track file: its preview is read,
    /// as before — it has sound.
    func testLinkedSoundNotYetExtractedIsNotSilent() async throws {
        let model = AlphaDCPModel()
        model.silentTransportDirectory = scratch
        keptModel = model
        defer { model.stopDCPPlayback() }
        model.createProject(title: "Test", profile: .smpte422, fps: 24)
        let document = try XCTUnwrap(model.document)
        var composition = DCPComposition(uuid: UUID(), standard: .smpte, title: "linked",
                                         reels: [DCPReel(picture: picture(24)), DCPReel(picture: picture(24))])
        composition.editRateNum = 24
        document.dcpCompositions = [composition]
        let wav = scratch.appendingPathComponent("stem.wav")
        try Self.silentWAV(seconds: 1, channels: 6).write(to: wav)
        let asset = try DCPAssetImporter.importAsset(at: wav)
        document.store.addPoolAsset(asset)
        let editor = ReelEditorModel(initial: document.dcpCompositions, document: document)
        editor.assignPoolAsset(reelIndex: 1, kind: .sound, assetID: asset.id)
        model.importRoutedSound(try XCTUnwrap(document.audioRouting))
        let linked = try XCTUnwrap(document.dcpCompositions.first)
        XCTAssertNotNil(linked.reels[1].soundSourceID, "linked")
        XCTAssertNil(linked.reels[1].sound?.filePath, "no track file yet")
        XCTAssertTrue(PlaybackMedia(linked).hasSound)
        compositions.append(linked)

        model.selectedCompositionID = linked.uuid
        model.startDCPPlayback(composition: linked, contentKeys: [:])
        try await waitFor({ !model.isSoundPending }, timeout: 120)
        XCTAssertNil(model.silentTransport)
        XCTAssertNotNil(model.referenceMediaURL, "its preview is what plays")
        XCTAssertFalse(saysAudioFailed(model))
    }

    // MARK: Between the two

    func testSwitchingBetweenSoundAndSilenceWhilePlayingPlaysOn() async throws {
        let a = try withSound("A"), s = pictureOnly("S")
        let model = model(with: [a, s])
        defer { model.stopDCPPlayback() }
        try await open(a, in: model)
        try await settle(model, at: 7)
        model.togglePlayPause()

        select(s, in: model)
        XCTAssertEqual(model.playbackEngine.playerView?.rate ?? 0, 0, "A's sound does not run under S's picture")
        try await waitFor { !model.isSoundPending }
        try await waitFor { model.playbackEngine.direction == .forward }
        XCTAssertEqual(model.silentTransport, .noSoundTrack)
        XCTAssertNil(model.referenceMediaURL)
        XCTAssertNil(model.playbackEngine.monitorOutput, "nothing routed")
        XCTAssertGreaterThanOrEqual(model.playbackEngine.currentTime, 7 - 0.05, "the same playhead")
        XCTAssertLessThan(model.playbackEngine.currentTime, 9)

        select(a, in: model)
        try await waitFor { !model.isSoundPending }
        try await waitFor { model.playbackEngine.direction == .forward }
        XCTAssertNil(model.silentTransport)
        XCTAssertNotNil(model.referenceMediaURL)
        XCTAssertEqual(model.playbackEngine.audioChannelCount, 6)
        model.pause()
    }

    func testSwitchingBetweenSoundAndSilencePausedStaysPausedAtThePlayhead() async throws {
        let a = try withSound("A"), s = pictureOnly("S")
        let model = model(with: [a, s])
        defer { model.stopDCPPlayback() }
        try await open(a, in: model)
        try await settle(model, at: 7)

        select(s, in: model)
        try await waitFor { !model.isSoundPending }
        try await waitFor { abs(model.playbackEngine.currentTime - 7) < 1e-6 }
        XCTAssertEqual(model.playbackEngine.direction, .paused)
        XCTAssertEqual(model.silentTransport, .noSoundTrack)

        select(a, in: model)
        try await waitFor { !model.isSoundPending }
        try await waitFor { model.referenceMediaURL != nil && abs(model.playbackEngine.currentTime - 7) < 1e-6 }
        XCTAssertEqual(model.playbackEngine.direction, .paused)
        XCTAssertNil(model.silentTransport)
    }

    /// Sound given to the silent CPL while it is open replaces its silent
    /// transport without the playhead moving; the undo that takes that sound
    /// away again puts the silent transport back, at the same place.
    func testSoundGivenAndUndoneKeepsThePlayhead() async throws {
        var s = pictureOnly("S", frames: 480)
        let model = model(with: [s])
        defer { model.stopDCPPlayback() }
        try await open(s, in: model)
        try await settle(model, at: 5)

        let store = try XCTUnwrap(model.store)
        store.snapshotForUndo()
        s.reels[0].sound = try soundFile(480)
        store.replaceComposition(at: 0, with: s)
        model.reloadCompositionPlaybackIfPlaying(s.uuid)
        try await waitFor { !model.isSoundPending }
        try await waitFor { model.referenceMediaURL != nil && abs(model.playbackEngine.currentTime - 5) < 1e-6 }
        XCTAssertNil(model.silentTransport, "the real sound replaced it")
        XCTAssertEqual(model.playbackEngine.audioChannelCount, 6)

        model.undo()
        try await waitFor { !model.isSoundPending }
        try await waitFor { model.silentTransport != nil && abs(model.playbackEngine.currentTime - 5) < 1e-6 }
        XCTAssertEqual(model.silentTransport, .noSoundTrack, "the only sound undone: silent again")
        XCTAssertNil(model.referenceMediaURL)
        XCTAssertEqual(model.playbackEngine.audioChannelCount, 0)
        XCTAssertFalse(saysAudioFailed(model))
    }

    /// An undo that removes the only sound while playing plays on, silent.
    func testRemovingTheOnlySoundWhilePlayingPlaysOnInSilence() async throws {
        let a = try withSound("A", frames: 480)
        var edited = a
        let model = model(with: [a])
        defer { model.stopDCPPlayback() }
        try await open(a, in: model)
        try await settle(model, at: 4)
        model.togglePlayPause()

        let store = try XCTUnwrap(model.store)
        edited.reels[0].sound = nil
        store.replaceComposition(at: 0, with: edited)
        model.reloadCompositionPlaybackIfPlaying(a.uuid)
        try await waitFor { !model.isSoundPending }
        try await waitFor { model.playbackEngine.direction == .forward }
        XCTAssertEqual(model.silentTransport, .noSoundTrack)
        XCTAssertGreaterThanOrEqual(model.playbackEngine.currentTime, 4 - 0.05)
        model.pause()
    }

    // MARK: The note follows what is open

    /// The note goes with what was open: a project replaced while a silent
    /// CPL was open does not keep saying "no sound".
    func testReplacingTheProjectClearsTheNote() async throws {
        let silent = pictureOnly()
        let model = model(with: [silent])
        defer { model.stopDCPPlayback() }
        try await open(silent, in: model)
        XCTAssertEqual(model.silentTransport, .noSoundTrack)
        model.store = DCPProjectStore(project: DCPProject(title: "other", compositions: []))
        XCTAssertNil(model.silentTransport)
        XCTAssertNil(model.playingCompositionID)
    }

    /// Two CPLs on one picture, neither with sound in the package: the
    /// mount is kept, the reason follows the CPL in view.
    func testTheReasonFollowsTheCPLInViewWhenTheMountIsKept() async throws {
        let vf = track("vf", [DCPReel(picture: picture(48),
                                      sound: DCPAssetRef(kind: .sound, editRateNum: 24,
                                                         intrinsicDuration: 48, duration: 48))])
        var plain = vf
        plain.uuid = UUID()
        plain.reels[0].sound = nil
        compositions.append(plain)
        XCTAssertEqual(PlaybackMedia(vf), PlaybackMedia(plain), "the same media")
        let model = model(with: [vf, plain])
        defer { model.stopDCPPlayback() }
        try await open(vf, in: model)
        XCTAssertEqual(model.silentTransport, .soundNotInThisPackage)

        select(plain, in: model)
        XCTAssertFalse(model.isSoundPending, "no load: the same media")
        XCTAssertEqual(model.silentTransport, .noSoundTrack, "this CPL has no sound track")
        select(vf, in: model)
        XCTAssertEqual(model.silentTransport, .soundNotInThisPackage)
    }

    /// The silent transport cannot be built: the player is emptied — never
    /// the previous CPL's sound under this picture — and it is said.
    func testASilentTransportThatCannotBeBuiltEmptiesThePlayer() async throws {
        let a = try withSound("A"), s = pictureOnly("S")
        let model = model(with: [a, s])
        defer { model.stopDCPPlayback() }
        try await open(a, in: model)
        XCTAssertNotNil(model.referenceMediaURL)
        // A folder that cannot be made: a file stands where it would go.
        let blocker = scratch.appendingPathComponent("blocker")
        try Data("x".utf8).write(to: blocker)
        model.silentTransportDirectory = blocker.appendingPathComponent("sub", isDirectory: true)

        select(s, in: model)
        try await waitFor { !model.isSoundPending }
        try await waitFor { self.saysAudioFailed(model) }
        XCTAssertFalse(model.hasMountedMedia, "A's sound is not left in the transport")
        XCTAssertNil(model.referenceMediaURL)
        XCTAssertNil(model.silentTransport)
        XCTAssertNil(model.playingCompositionID)
        model.togglePlayPause()
        XCTAssertEqual(model.playbackEngine.direction, .paused, "Play has nothing to run")
    }

    // MARK: Helpers

    static func silentWAV(seconds: Int, channels: Int) -> Data {
        let frames = 48_000 * seconds
        let dataSize = frames * channels * 3
        var bytes = [UInt8]()
        func append(_ string: String) { bytes.append(contentsOf: string.utf8) }
        func u32(_ value: Int) { bytes.append(contentsOf: (0..<4).map { UInt8((value >> (8 * $0)) & 0xFF) }) }
        func u16(_ value: Int) { bytes.append(contentsOf: (0..<2).map { UInt8((value >> (8 * $0)) & 0xFF) }) }
        append("RIFF"); u32(36 + dataSize); append("WAVE")
        append("fmt "); u32(16); u16(1); u16(channels); u32(48_000)
        u32(48_000 * channels * 3); u16(channels * 3); u16(24)
        append("data"); u32(dataSize)
        bytes.append(contentsOf: [UInt8](repeating: 0, count: dataSize))
        return Data(bytes)
    }
}
