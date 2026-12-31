import XCTest
import AVFoundation
@testable import AlphaDCPApp
import AlphaDCPKit
import AlphaSubCore
import AlphaSubDCPRead
import AlphaSubDCPWrite

/// The player follows the CPL in view (cobaltfilms/AlphaDCP#46): two CPLs
/// with their own assets, and selecting the second must open the second's
/// picture and sound — a new load, through the same sound wait and picture
/// gate as "Play this CPL", at the same playhead.
@MainActor
final class PreviewFollowsCPLTests: XCTestCase {

    private var scratch: URL!
    private var compositions: [DCPComposition] = []

    override func setUpWithError() throws {
        try XCTSkipIf(FFTool.ffmpeg == nil || FFTool.ffprobe == nil, "ffmpeg not installed")
        scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("follows-cpl-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        for c in compositions { try? FileManager.default.removeItem(at: DCPMediaExtractor.cacheDirectory(for: c)) }
        if let scratch { try? FileManager.default.removeItem(at: scratch) }
    }

    /// A CPL of one reel with its own sound file and its own picture file.
    /// The picture file is never written: it is told apart by its path, and
    /// the sound is the clock the test reads.
    private func composition(title: String, sound: URL? = nil, picturePath: String? = nil,
                             frames: Int = 480) throws -> DCPComposition {
        let soundURL = sound ?? scratch.appendingPathComponent("\(UUID().uuidString)_snd.mxf")
        if sound == nil {
            _ = try SMPTEMXFWriter.writeSilence(channels: 6, editRateNum: 24, durationFrames: frames,
                                                interOpLabels: false, assetUUID: UUID(), to: soundURL)
        }
        let picture = DCPAssetRef(kind: .picture, editRateNum: 24, intrinsicDuration: frames, duration: frames,
                                  filePath: picturePath ?? scratch.appendingPathComponent("\(UUID().uuidString)_pic.mxf").path)
        let reel = DCPReel(picture: picture,
                           sound: DCPAssetRef(kind: .sound, editRateNum: 24, intrinsicDuration: frames,
                                              duration: frames, filePath: soundURL.path))
        let c = DCPComposition(standard: .smpte, title: title, reels: [reel])
        compositions.append(c)
        return c
    }

    private func model(with compositions: [DCPComposition]) -> AlphaDCPModel {
        let model = AlphaDCPModel()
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

    /// What the selection does (the window's outline selection, which the CPL
    /// tabs and the Composition list both set).
    private func select(_ composition: DCPComposition, in model: AlphaDCPModel) {
        model.selectedCompositionID = composition.uuid
        model.followSelectedComposition()
    }

    func testAnOpenedProjectShowsItsFirstCPLPaused() async throws {
        let a = try composition(title: "A"), b = try composition(title: "B")
        let model = model(with: [a, b])
        defer { model.stopDCPPlayback() }

        model.showOpenedProject()
        XCTAssertEqual(model.playingCompositionID, a.uuid, "no Play This CPL to press")
        try await waitFor { !model.isSoundPending }
        XCTAssertNotNil(model.referenceMediaURL)
        XCTAssertEqual(model.playbackEngine.direction, .paused)
    }

    func testAProjectWithNothingToPlayDoesNotKeepThePreviousSound() async throws {
        let a = try composition(title: "A")
        let model = model(with: [a])
        defer { model.stopDCPPlayback() }
        try await open(a, in: model)
        XCTAssertTrue(model.hasMountedMedia)

        model.createProject(title: "next", profile: .smpteBv21, fps: 24)
        XCTAssertNil(model.playingCompositionID)
        XCTAssertNil(model.referenceMediaURL)
        XCTAssertFalse(model.hasMountedMedia, "Play must not play the previous project")
    }

    func testSelectingACPLWithOtherAssetsOpensItsPictureAndSoundAtTheSamePlace() async throws {
        let a = try composition(title: "A"), b = try composition(title: "B")
        let model = model(with: [a, b])
        defer { model.stopDCPPlayback() }
        try await open(a, in: model)
        let soundA = try XCTUnwrap(model.referenceMediaURL)
        model.playbackEngine.seek(to: 7)
        try await waitFor { abs(model.playbackEngine.currentTime - 7) < 0.05 }

        select(b, in: model)
        XCTAssertEqual(model.playingCompositionID, b.uuid, "the player follows the CPL in view")
        XCTAssertTrue(model.isSoundPending, "a new load, through the sound wait")
        XCTAssertEqual(model.pictureClockGate?.heldTime ?? -1, 7, accuracy: 0.05,
                       "the new picture is parked at the playhead until its sound is in")
        try await waitFor { !model.isSoundPending }
        XCTAssertNotEqual(model.referenceMediaURL, soundA, "B's sound, not A's")
        try await waitFor { abs(model.playbackEngine.currentTime - 7) < 0.05 }
        XCTAssertEqual(model.playbackEngine.currentTime, 7, accuracy: 0.05, "the same playhead")
        XCTAssertEqual(model.playbackEngine.direction, .paused, "paused, it stays paused")
    }

    func testSelectingAnotherCPLWhilePlayingPlaysOnOnceItsSoundIsIn() async throws {
        let a = try composition(title: "A"), b = try composition(title: "B")
        let model = model(with: [a, b])
        defer { model.stopDCPPlayback() }
        try await open(a, in: model)
        model.togglePlayPause()
        XCTAssertEqual(model.playbackEngine.direction, .forward)

        select(b, in: model)
        XCTAssertEqual(model.playbackEngine.playerView?.rate ?? 0, 0,
                       "A's sound does not run on under B's picture")
        try await waitFor { !model.isSoundPending }
        try await waitFor { model.playbackEngine.direction == .forward }
        XCTAssertNotEqual(model.playbackEngine.playerView?.rate ?? 0, 0)
        XCTAssertEqual(model.playingCompositionID, b.uuid)
        model.togglePlayPause()
    }

    func testTwoCPLsPlayingTheSameMediaCarryOnWithoutALoad() async throws {
        let a = try composition(title: "A")
        let shared = try XCTUnwrap(a.reels.first?.sound?.filePath)
        let b = try composition(title: "B", sound: URL(fileURLWithPath: shared),
                                picturePath: a.reels.first?.picture?.filePath)
        let model = model(with: [a, b])
        defer { model.stopDCPPlayback() }
        try await open(a, in: model)
        model.togglePlayPause()

        select(b, in: model)
        XCTAssertFalse(model.isSoundPending, "nothing to load: the same picture and sound")
        XCTAssertEqual(model.playingCompositionID, a.uuid)
        XCTAssertEqual(model.playbackEngine.direction, .forward, "playback carries on untouched")
        model.togglePlayPause()
    }

    func testASelectionAloneOpensNothing() throws {
        let a = try composition(title: "A"), b = try composition(title: "B")
        let model = model(with: [a, b])
        select(b, in: model)
        XCTAssertNil(model.playingCompositionID)
        XCTAssertFalse(model.isSoundPending)
    }

    /// B1: open CPL 1, duplicate it (the same media), give the copy another
    /// picture — the player follows the copy in view.
    func testAnEditGivingTheCPLInViewOtherMediaIsFollowed() async throws {
        let a = try composition(title: "A")
        var copy = a
        copy.uuid = UUID()
        let model = model(with: [a, copy])
        defer { model.stopDCPPlayback() }
        try await open(a, in: model)
        select(copy, in: model)
        XCTAssertEqual(model.playingCompositionID, a.uuid, "the same media: nothing loaded yet")

        // The reel editor gives the copy its own sound (and picture).
        let other = try composition(title: "other")
        copy.reels = other.reels
        let store = try XCTUnwrap(model.store)
        store.replaceComposition(at: 1, with: copy)
        model.reloadCompositionPlaybackIfPlaying(copy.uuid)
        XCTAssertEqual(model.playingCompositionID, copy.uuid, "the copy in view is followed once it differs")
        try await waitFor { !model.isSoundPending }
    }

    /// B2: an empty CPL selected while another is open: the player is
    /// emptied, with no error.
    func testAnEmptyCPLEmptiesThePlayerWithoutAnError() async throws {
        let a = try composition(title: "A")
        let empty = DCPComposition(standard: .smpte, title: "new", reels: [DCPReel()])
        let model = model(with: [a, empty])
        defer { model.stopDCPPlayback() }
        try await open(a, in: model)
        // A's own picture file is never written here: what it says is A's.
        try await waitFor { !model.isOpeningPicture }
        model.dismissMessage()
        model.togglePlayPause()

        select(empty, in: model)
        XCTAssertNil(model.playingCompositionID)
        XCTAssertNil(model.dcpPicture)
        XCTAssertNil(model.referenceMediaURL)
        XCTAssertNil(model.playbackEngine.playerView?.currentItem, "A's sound is not left playable")
        XCTAssertFalse(model.playbackEngine.isVideoLoaded)
        XCTAssertEqual(model.playbackEngine.direction, .paused)
        XCTAssertFalse(model.isSoundPending)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertNil(model.message, "an empty CPL is not a fault: \(model.message ?? "")")
    }

    /// A CPL whose key is missing: the player is emptied (A's sound taken
    /// out), no load known to fail is started, it is said once and not on
    /// every visit; back on A, A opens again where it was.
    func testALockedCPLEmptiesThePlayerAndIsSaidOnce() async throws {
        let a = try composition(title: "A")
        var locked = try composition(title: "locked")
        locked.reels[0].picture?.keyID = UUID()
        locked.reels[0].sound?.keyID = UUID()
        let model = model(with: [a, locked])
        defer { model.stopDCPPlayback() }
        try await open(a, in: model)
        try await waitFor { !model.isOpeningPicture }
        model.dismissMessage()
        model.playbackEngine.seek(to: 6)
        try await waitFor { abs(model.playbackEngine.currentTime - 6) < 0.05 }

        select(locked, in: model)
        XCTAssertNil(model.playingCompositionID, "no load that is known to fail")
        XCTAssertFalse(model.isSoundPending)
        XCTAssertNil(model.playbackEngine.playerView?.currentItem, "A's sound was taken out")
        XCTAssertNotNil(model.message, "said")
        XCTAssertEqual(model.emptiedByFollow?.playhead ?? -1, 6, accuracy: 0.05, "the playhead is kept")

        model.dismissMessage()
        select(a, in: model)
        try await waitFor { !model.isSoundPending }
        try await waitFor { abs(model.playbackEngine.currentTime - 6) < 0.05 }
        try await waitFor { !model.isOpeningPicture }
        model.dismissMessage()
        select(locked, in: model)
        XCTAssertNil(model.message, "not said again on the next visit")
    }

    /// Play CPL 1, add a new empty CPL (selected), click back on CPL 1: CPL 1
    /// comes back, its picture and sound at its playhead, paused.
    func testBackFromAnEmptyCPLTheOpenCPLComesBackWhereItWas() async throws {
        let a = try composition(title: "A")
        let empty = DCPComposition(standard: .smpte, title: "new", reels: [DCPReel()])
        let model = model(with: [a, empty])
        defer { model.stopDCPPlayback() }
        try await open(a, in: model)
        model.playbackEngine.seek(to: 9)
        try await waitFor { abs(model.playbackEngine.currentTime - 9) < 0.05 }
        model.togglePlayPause()

        select(empty, in: model)
        XCTAssertNil(model.playingCompositionID)
        select(a, in: model)
        XCTAssertEqual(model.playingCompositionID, a.uuid, "CPL 1 comes back")
        try await waitFor { !model.isSoundPending }
        try await waitFor { abs(model.playbackEngine.currentTime - 9) < 0.1 }
        XCTAssertEqual(model.playbackEngine.currentTime, 9, accuracy: 0.1, "at its playhead")
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(model.playbackEngine.direction, .paused, "paused")
        XCTAssertNil(model.emptiedByFollow)
    }

    /// …and a picture (and sound) assigned to the new CPL appears.
    /// A new project has opened nothing yet: the first asset placed on its
    /// reel opens the CPL all the same (what a drop on the timeline calls).
    func testTheFirstAssetOfANewProjectOpensByItself() async throws {
        let model = AlphaDCPModel()
        defer { model.stopDCPPlayback() }
        model.createProject(title: "new", profile: .smpteBv21, fps: 24)
        let store = try XCTUnwrap(model.store)
        var first = try XCTUnwrap(store.project.compositions.first)
        XCTAssertNil(model.playingCompositionID)

        first.reels = try composition(title: "media").reels
        store.replaceComposition(at: 0, with: first)
        model.reloadCompositionPlaybackIfPlaying(first.uuid)
        XCTAssertEqual(model.playingCompositionID, first.uuid, "no Play This CPL to press")
        try await waitFor { !model.isSoundPending }
        XCTAssertEqual(model.playbackEngine.direction, .paused)
    }

    func testMediaGivenToTheEmptyCPLInViewIsOpened() async throws {
        let a = try composition(title: "A")
        var fresh = DCPComposition(standard: .smpte, title: "new", reels: [DCPReel()])
        let model = model(with: [a, fresh])
        defer { model.stopDCPPlayback() }
        try await open(a, in: model)
        select(fresh, in: model)
        XCTAssertNil(model.playingCompositionID)

        fresh.reels = try composition(title: "media").reels
        try XCTUnwrap(model.store).replaceComposition(at: 1, with: fresh)
        model.reloadCompositionPlaybackIfPlaying(fresh.uuid)
        XCTAssertEqual(model.playingCompositionID, fresh.uuid, "the new CPL's media opens")
        try await waitFor { !model.isSoundPending }
        XCTAssertNotNil(model.playbackEngine.playerView?.currentItem)
    }

    /// The playing CPL shortened under its playhead while playing: its last
    /// frame, paused — never a jump to the start and a roll.
    func testShortenedUnderThePlayheadWhilePlayingParksOnTheLastFrame() async throws {
        var a = try composition(title: "A", frames: 480)
        let model = model(with: [a])
        defer { model.stopDCPPlayback() }
        try await open(a, in: model)
        model.playbackEngine.seek(to: 12)
        try await waitFor { abs(model.playbackEngine.currentTime - 12) < 0.05 }
        model.togglePlayPause()

        a.reels[0].picture?.duration = 96
        a.reels[0].sound?.duration = 96
        try XCTUnwrap(model.store).replaceComposition(at: 0, with: a)
        model.reloadCompositionPlaybackIfPlaying(a.uuid)
        XCTAssertFalse(model.resumesWhenSoundIsIn, "nothing to play on into")
        try await waitFor { !model.isSoundPending }
        try await waitFor { abs(model.playbackEngine.currentTime - 95.0 / 24) < 0.05 }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(model.playbackEngine.direction, .paused)
        XCTAssertEqual(model.playbackEngine.currentTime, 95.0 / 24, accuracy: 0.05, "the last frame, not 0")
    }

    /// Keys imported while the locked CPL is in view (the player emptied for
    /// it): it opens, without another tab click.
    func testKeysForTheLockedCPLInViewOpenIt() async throws {
        let a = try composition(title: "A")
        var locked = try composition(title: "locked")
        locked.reels[0].sound?.keyID = UUID()
        let model = model(with: [a, locked])
        defer { model.stopDCPPlayback() }
        try await open(a, in: model)
        select(locked, in: model)
        XCTAssertNil(model.playingCompositionID)
        XCTAssertTrue(model.lockedCompositionsNoted.contains(locked.uuid))

        // The key arrives (its value does not matter here: the CPL is no
        // longer locked, so it is opened).
        model.contentKeys[try XCTUnwrap(locked.reels[0].sound?.keyID)] = Data(repeating: 1, count: 16)
        model.reloadPlaybackAfterUnlock()
        XCTAssertEqual(model.playingCompositionID, locked.uuid, "the locked CPL in view opens")
        XCTAssertFalse(model.lockedCompositionsNoted.contains(locked.uuid))
        try await waitFor { !model.isSoundPending }
    }

    /// The race in the sound wait: a load superseded before it mounts — by a
    /// re-read under the same gate — still ends the wait, and the transport
    /// works.
    func testASupersededLoadUnderALiveGateStillEndsTheWait() async throws {
        let a = try composition(title: "A"), b = try composition(title: "B")
        let model = model(with: [a, b])
        defer { model.stopDCPPlayback() }
        // Two sounds on disk, from the cache.
        try await open(b, in: model)
        let otherWAV = try XCTUnwrap(model.referenceMediaURL)
        try await open(a, in: model)
        let wavA = try XCTUnwrap(model.referenceMediaURL)

        // A live wait, as `startDCPPlayback` sets one up.
        let gate = PictureClockGate(heldAt: 0)
        model.pictureClockGate = gate
        model.isSoundPending = true
        let engine = model.playbackEngine
        model.loadReferenceMedia(from: wavA, then: { _ in
            Task { @MainActor in
                await gate.follow(when: { engine.playerView?.currentTime().seconds }, within: 0.05, timeout: 0.5)
                guard model.pictureClockGate === gate else { return }
                model.soundWaitEnded(for: gate)
            }
        })
        // The re-read's own load, asked in the same turn: it supersedes the
        // main one before that can mount.
        model.loadReferenceMedia(from: otherWAV)

        try await waitFor({ !model.isSoundPending }, timeout: 10)
        XCTAssertFalse(model.isSoundPending, "the wait is lowered")
        XCTAssertNil(gate.heldTime, "the picture follows")
        try await waitFor { model.playbackEngine.isVideoLoaded }
        model.togglePlayPause()
        XCTAssertEqual(model.playbackEngine.direction, .forward, "the transport is usable")
        model.togglePlayPause()
    }

    /// The same race during the file read, through the production `loaded`
    /// closure, with a resume pending (a reload while playing): the wait is
    /// lowered, and the sound that never went in is not resumed.
    func testASupersededLoadDuringItsFileReadEndsTheWaitWithoutResuming() async throws {
        let a = try composition(title: "A"), b = try composition(title: "B")
        let model = model(with: [a, b])
        defer { model.stopDCPPlayback() }
        try await open(b, in: model)
        let otherWAV = try XCTUnwrap(model.referenceMediaURL)
        try await open(a, in: model)
        model.togglePlayPause()
        XCTAssertEqual(model.playbackEngine.direction, .forward)

        // A reload while playing: its sound is cached, so it is handed to the
        // transport at once, and it would resume once in.
        model.startDCPPlayback(composition: a, contentKeys: [:])
        XCTAssertTrue(model.resumesWhenSoundIsIn)
        XCTAssertNil(model.reextractAudio)
        // Set in the same turn as the main load is handed to the transport
        // (and takes its number); then let its Task start reading the file.
        while model.reextractAudio == nil { await Task.yield() }
        for _ in 0..<3 { await Task.yield() }
        // A re-read's own load lands first (as `reloadAudio` hands it over).
        model.loadReferenceMedia(from: otherWAV)

        try await waitFor({ !model.isSoundPending }, timeout: 10)
        XCTAssertFalse(model.isSoundPending, "the wait is lowered")
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(model.playbackEngine.direction, .paused, "nothing resumed that never went in")
        XCTAssertEqual(model.referenceMediaURL, otherWAV)
    }

    /// Play CPL 1, pause, add an empty CPL (selected), press Space on the
    /// empty player, back on CPL 1: it reopens paused.
    func testReopeningAfterAnEmptyCPLStaysPausedEvenAfterSpace() async throws {
        let a = try composition(title: "A")
        let empty = DCPComposition(standard: .smpte, title: "new", reels: [DCPReel()])
        let model = model(with: [a, empty])
        defer { model.stopDCPPlayback() }
        try await open(a, in: model)
        model.togglePlayPause()
        model.togglePlayPause()
        XCTAssertEqual(model.playbackEngine.direction, .paused)

        select(empty, in: model)
        model.togglePlayPause()                        // Space on the empty player
        XCTAssertEqual(model.playbackEngine.direction, .paused, "nothing to play: refused")
        model.shuttleForward()
        XCTAssertEqual(model.playbackEngine.direction, .paused)

        select(a, in: model)
        try await waitFor { !model.isSoundPending }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(model.playbackEngine.direction, .paused, "reopened paused")
        XCTAssertEqual(model.playbackEngine.playerView?.rate ?? 1, 0)
    }

    /// An emptied player leaves the monitoring idle: no routed output, nothing
    /// readable to solo.
    func testAnEmptiedPlayerLeavesTheMonitoringIdle() async throws {
        let a = try composition(title: "A")
        let empty = DCPComposition(standard: .smpte, title: "new", reels: [DCPReel()])
        let model = model(with: [a, empty])
        defer { model.stopDCPPlayback() }
        try await open(a, in: model)
        select(empty, in: model)
        XCTAssertNil(model.playbackEngine.monitorOutput)
        XCTAssertNil(model.playingPackageChannels)
        XCTAssertNil(model.reextractAudio)
    }

    /// An undo that takes away the media given to the CPL in view is
    /// followed like the edit it undoes.
    func testUndoOfMediaGivenToTheCPLInViewIsFollowed() async throws {
        let a = try composition(title: "A")
        var fresh = DCPComposition(standard: .smpte, title: "new", reels: [DCPReel()])
        let model = model(with: [a, fresh])
        defer { model.stopDCPPlayback() }
        try await open(a, in: model)
        select(fresh, in: model)

        let store = try XCTUnwrap(model.store)
        store.snapshotForUndo()
        fresh.reels = try composition(title: "media").reels
        store.replaceComposition(at: 1, with: fresh)
        model.reloadCompositionPlaybackIfPlaying(fresh.uuid)
        XCTAssertEqual(model.playingCompositionID, fresh.uuid)
        try await waitFor { !model.isSoundPending }

        model.undo()
        XCTAssertNil(model.playingCompositionID, "empty again: the player is emptied")
        XCTAssertNil(model.playbackEngine.playerView?.currentItem)
        model.redo()
        XCTAssertEqual(model.playingCompositionID, fresh.uuid, "and redone, opened again")
        try await waitFor { !model.isSoundPending }
    }

    func testAPlayheadOnOrPastTheLastFrameIsAtTheEnd() throws {
        let media = PlaybackMedia(try composition(title: "A", frames: 96))
        XCTAssertEqual(media.playhead(for: 95.0 / 24).atEnd, true, "on the last frame: >=")
        XCTAssertEqual(media.playhead(for: 20).seconds, 95.0 / 24, accuracy: 1e-9)
        XCTAssertEqual(media.playhead(for: 2).atEnd, false)
        XCTAssertEqual(media.playhead(for: 2).seconds, 2)
    }

    /// B3: A→B→A while playing plays on: the second change counts the first
    /// one's pending resume.
    func testABackAndForthWhilePlayingPlaysOn() async throws {
        let a = try composition(title: "A"), b = try composition(title: "B")
        let model = model(with: [a, b])
        defer { model.stopDCPPlayback() }
        try await open(a, in: model)
        model.togglePlayPause()
        select(b, in: model)
        XCTAssertTrue(model.resumesWhenSoundIsIn)
        select(a, in: model)
        XCTAssertTrue(model.resumesWhenSoundIsIn, "the pending resume carries over")
        try await waitFor { !model.isSoundPending }
        try await waitFor { model.playbackEngine.direction == .forward }
        XCTAssertEqual(model.playingCompositionID, a.uuid)
        model.togglePlayPause()
    }

    /// B3: the operator's pause during the wait still wins.
    func testAPauseDuringTheWaitStillWins() async throws {
        let a = try composition(title: "A"), b = try composition(title: "B")
        let model = model(with: [a, b])
        defer { model.stopDCPPlayback() }
        try await open(a, in: model)
        model.togglePlayPause()
        select(b, in: model)
        model.togglePlayPause()                       // pause during the wait
        XCTAssertFalse(model.resumesWhenSoundIsIn)
        select(a, in: model)
        XCTAssertFalse(model.resumesWhenSoundIsIn)
        try await waitFor { !model.isSoundPending }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(model.playbackEngine.direction, .paused)
    }

    /// B4: a playhead past the new CPL's end lands on its last frame, paused.
    func testAPlayheadPastTheNewEndIsPutOnTheLastFramePaused() async throws {
        let long = try composition(title: "long", frames: 480)
        let short = try composition(title: "short", frames: 96)
        let model = model(with: [long, short])
        defer { model.stopDCPPlayback() }
        try await open(long, in: model)
        model.playbackEngine.seek(to: 12)
        try await waitFor { abs(model.playbackEngine.currentTime - 12) < 0.05 }
        model.togglePlayPause()

        select(short, in: model)
        XCTAssertFalse(model.resumesWhenSoundIsIn, "not played on at the end")
        try await waitFor { !model.isSoundPending }
        try await waitFor { abs(model.playbackEngine.currentTime - 95.0 / 24) < 0.05 }
        XCTAssertEqual(model.playbackEngine.currentTime, 95.0 / 24, accuracy: 0.05, "the last frame")
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(model.playbackEngine.direction, .paused)
    }

    func testTheMediaComparisonSeesPictureSoundAndReelLength() throws {
        let a = try composition(title: "A")
        var b = a
        b.uuid = UUID()
        XCTAssertEqual(PlaybackMedia(a), PlaybackMedia(b), "another CPL, the same media")
        b.reels[0].picture?.filePath = "/elsewhere/pic.mxf"
        XCTAssertNotEqual(PlaybackMedia(a), PlaybackMedia(b), "another picture")
        b = a
        b.reels[0].sound?.entryPoint = 24
        XCTAssertNotEqual(PlaybackMedia(a), PlaybackMedia(b), "the same sound from elsewhere")
        b = a
        b.reels[0].picture?.duration = 240
        XCTAssertNotEqual(PlaybackMedia(a), PlaybackMedia(b), "a shorter reel")
    }
}
