import XCTest
import Combine
import AVFoundation
@testable import AlphaDCPApp
import AlphaDCPKit
import AlphaSubCore
import AlphaSubDCPRead
import AlphaSubDCPWrite

/// "Play this CPL" puts the picture up before the sound is read (GitHub issue
/// cobaltfilms/AlphaDCP#3). Meanwhile the transport must not play or move
/// anything, the wait must end however the sound turns out, a reload must
/// carry on playing, a cached sound must open exactly as before, and the note
/// about the sound must never take the place of a diagnostic.
@MainActor
final class PlayThisCPLSoundWaitTests: XCTestCase {

    private var scratch: URL!
    private var compositions: [DCPComposition] = []

    override func setUpWithError() throws {
        try XCTSkipIf(FFTool.ffmpeg == nil || FFTool.ffprobe == nil, "ffmpeg not installed")
        scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("sound-wait-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        for c in compositions { try? FileManager.default.removeItem(at: DCPMediaExtractor.cacheDirectory(for: c)) }
        if let scratch { try? FileManager.default.removeItem(at: scratch) }
    }

    /// `reels` reels of six-channel silence, `frames` long each, no picture.
    private func soundOnly(reels: Int, frames: Int, missing: Bool = false,
                           uuid: UUID = UUID()) throws -> DCPComposition {
        let url = scratch.appendingPathComponent("\(UUID().uuidString).mxf")
        if !missing {
            _ = try SMPTEMXFWriter.writeSilence(channels: 6, editRateNum: 24, durationFrames: frames,
                                                interOpLabels: false, assetUUID: UUID(), to: url)
        }
        let reel = DCPReel(sound: DCPAssetRef(kind: .sound, editRateNum: 24, intrinsicDuration: frames,
                                              duration: frames, filePath: url.path))
        let composition = DCPComposition(uuid: uuid, standard: .smpte, title: "wait",
                                          reels: Array(repeating: reel, count: reels))
        compositions.append(composition)
        return composition
    }

    private func waitFor(_ condition: () -> Bool, timeout: TimeInterval = 60) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { return XCTFail("timed out") }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    /// Opens `composition` and waits until its sound is in and playable.
    private func open(_ composition: DCPComposition, in model: AlphaDCPModel) async throws {
        model.startDCPPlayback(composition: composition, contentKeys: [:])
        try await waitFor { !model.isSoundPending }
        try await waitFor { model.playbackEngine.isVideoLoaded }
    }

    func testPlayDuringExtractionPlaysNothingAndTheSoundDoesNotStartByItself() async throws {
        // Long enough to be caught extracting: 30 reels of 30 s.
        let composition = try soundOnly(reels: 30, frames: 720)
        let model = AlphaDCPModel()
        defer { model.stopDCPPlayback() }
        model.startDCPPlayback(composition: composition, contentKeys: [:])
        XCTAssertTrue(model.isSoundPending)

        model.togglePlayPause()
        model.shuttleForward()
        XCTAssertEqual(model.playbackEngine.direction, .paused)
        XCTAssertEqual(model.playbackEngine.playerView?.rate ?? 0, 0)

        try await waitFor { !model.isSoundPending }
        XCTAssertNotNil(model.referenceMediaURL)
        XCTAssertNil(model.pictureClockGate?.heldTime)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(model.playbackEngine.direction, .paused)
        XCTAssertEqual(model.playbackEngine.playerView?.rate ?? 0, 0, "the new sound started by itself")

        model.togglePlayPause()
        XCTAssertEqual(model.playbackEngine.direction, .forward, "Play works once the sound is in")
        model.togglePlayPause()
    }

    func testStepsSeeksAndScrubsDuringTheWaitMoveNothingAndAreNotReplayed() async throws {
        let model = AlphaDCPModel()
        defer { model.stopDCPPlayback() }
        try await open(try soundOnly(reels: 1, frames: 480), in: model)
        model.playbackEngine.seek(to: 4)
        try await waitFor { abs(model.playbackEngine.currentTime - 4) < 0.05 }

        model.startDCPPlayback(composition: try soundOnly(reels: 20, frames: 720), contentKeys: [:])
        XCTAssertTrue(model.isSoundPending)
        model.stepForward()
        model.stepBackward()
        model.seek(to: 12)
        model.beginScrubbing()
        model.scrub(to: 15)
        model.endScrubbing()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(model.playbackEngine.currentTime, 4, accuracy: 0.05,
                       "the media being replaced must not move")

        try await waitFor { !model.isSoundPending }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(model.playbackEngine.playerView?.currentTime().seconds ?? -1, 0, accuracy: 0.05,
                       "nothing pressed during the wait is replayed after it")
        model.stepForward()
        try await waitFor { model.playbackEngine.currentTime > 0 }
    }

    func testStartingAnotherCompositionStopsTheTransport() async throws {
        let model = AlphaDCPModel()
        defer { model.stopDCPPlayback() }
        try await open(try soundOnly(reels: 1, frames: 240), in: model)
        model.togglePlayPause()
        XCTAssertEqual(model.playbackEngine.direction, .forward)

        model.startDCPPlayback(composition: try soundOnly(reels: 10, frames: 720), contentKeys: [:])
        XCTAssertEqual(model.playbackEngine.direction, .paused)
        XCTAssertEqual(model.playbackEngine.playerView?.rate ?? 0, 0)
        try await waitFor { !model.isSoundPending }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(model.playbackEngine.direction, .paused, "another composition does not start by itself")
        XCTAssertEqual(model.playbackEngine.playerView?.rate ?? 0, 0)
    }

    func testAReloadWhilePlayingPlaysOnOnceTheSoundIsIn() async throws {
        let model = AlphaDCPModel()
        defer { model.stopDCPPlayback() }
        let id = UUID()
        try await open(try soundOnly(reels: 1, frames: 480, uuid: id), in: model)
        model.togglePlayPause()
        XCTAssertEqual(model.playbackEngine.direction, .forward)

        // The same composition with another sound asset: re-extracted.
        model.queueSeek(model.playbackEngine.currentTime)
        model.startDCPPlayback(composition: try soundOnly(reels: 20, frames: 720, uuid: id), contentKeys: [:])
        XCTAssertEqual(model.playbackEngine.playerView?.rate ?? 0, 0, "paused while the sound is not ready")
        try await waitFor { !model.isSoundPending }
        try await waitFor { model.playbackEngine.direction == .forward }
        XCTAssertNotEqual(model.playbackEngine.playerView?.rate ?? 0, 0)
        model.togglePlayPause()
    }

    func testAReloadTheOperatorPausedDuringTheWaitStaysPaused() async throws {
        let model = AlphaDCPModel()
        defer { model.stopDCPPlayback() }
        let id = UUID()
        try await open(try soundOnly(reels: 1, frames: 480, uuid: id), in: model)
        model.togglePlayPause()
        model.startDCPPlayback(composition: try soundOnly(reels: 20, frames: 720, uuid: id), contentKeys: [:])
        XCTAssertTrue(model.isSoundPending)
        model.togglePlayPause()          // the operator's pause
        try await waitFor { !model.isSoundPending }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(model.playbackEngine.direction, .paused)
        XCTAssertEqual(model.playbackEngine.playerView?.rate ?? 0, 0)
    }

    func testAReloadThatWasPausedStaysPaused() async throws {
        let model = AlphaDCPModel()
        defer { model.stopDCPPlayback() }
        let id = UUID()
        try await open(try soundOnly(reels: 1, frames: 480, uuid: id), in: model)
        model.startDCPPlayback(composition: try soundOnly(reels: 2, frames: 480, uuid: id), contentKeys: [:])
        try await waitFor { !model.isSoundPending }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(model.playbackEngine.direction, .paused)
    }

    /// A cached sound opens as it did before the wait existed: the views never
    /// see the transport disabled, not even for a moment.
    func testACachedSoundNeverPublishesAWait() async throws {
        let composition = try soundOnly(reels: 2, frames: 480)
        let model = AlphaDCPModel()
        defer { model.stopDCPPlayback() }
        try await open(composition, in: model)
        model.stopDCPPlayback()

        var seen: [Bool] = []
        let watch = model.$isWaitingForSound.sink { seen.append($0) }
        defer { watch.cancel() }
        try await open(composition, in: model)
        XCTAssertFalse(seen.contains(true), "a cached sound published a wait: \(seen)")
    }

    func testTheWaitEndsWhenTheSoundFails() async throws {
        let model = AlphaDCPModel()
        defer { model.stopDCPPlayback() }
        model.startDCPPlayback(composition: try soundOnly(reels: 1, frames: 48, missing: true), contentKeys: [:])
        try await waitFor { !model.isSoundPending }
        XCTAssertFalse(model.isWaitingForSound)
        XCTAssertNil(model.pictureClockGate?.heldTime)
    }

    func testTheWaitEndsForACompositionWithNoSound() async throws {
        let composition = DCPComposition(standard: .smpte, title: "silent",
                                         reels: [DCPReel(picture: DCPAssetRef(kind: .picture, editRateNum: 24,
                                                                              intrinsicDuration: 48, duration: 48))])
        compositions.append(composition)
        let model = AlphaDCPModel()
        defer { model.stopDCPPlayback() }
        model.startDCPPlayback(composition: composition, contentKeys: [:])
        try await waitFor { !model.isSoundPending }
        XCTAssertNil(model.pictureClockGate?.heldTime)
    }

    func testTheWaitEndsWhenTheOpenIsCancelled() async throws {
        let model = AlphaDCPModel()
        model.startDCPPlayback(composition: try soundOnly(reels: 20, frames: 720), contentKeys: [:])
        let gate = try XCTUnwrap(model.pictureClockGate)
        model.stopDCPPlayback()
        XCTAssertFalse(model.isSoundPending)
        XCTAssertFalse(model.isWaitingForSound)
        XCTAssertNil(gate.heldTime)

        // Replaced by another composition: the first gate is let go, and the
        // second wait is not ended by the first one's end.
        model.startDCPPlayback(composition: try soundOnly(reels: 20, frames: 720), contentKeys: [:])
        let replaced = try XCTUnwrap(model.pictureClockGate)
        model.startDCPPlayback(composition: try soundOnly(reels: 1, frames: 48), contentKeys: [:])
        try await waitFor { replaced.heldTime == nil }
        try await waitFor { !model.isSoundPending }
        model.stopDCPPlayback()
    }

    /// A sound-only composition waits for its sound too, and says so — but
    /// the diagnostic about its reels is what the window's message keeps: the
    /// note is the viewer's own, it never replaces a message.
    func testASoundOnlyCompositionSaysItIsWaitingAndKeepsItsDiagnostic() async throws {
        let composition = try soundOnly(reels: 10, frames: 720)
        let model = AlphaDCPModel()
        defer { model.stopDCPPlayback() }
        model.startDCPPlayback(composition: composition, contentKeys: [:])
        var sawNote = false
        while model.isSoundPending {
            sawNote = sawNote || model.showsSoundReadingNotice
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(sawNote, "the transport was dead with nothing said")
        XCTAssertFalse(model.showsSoundReadingNotice)
        let message = try XCTUnwrap(model.message)
        XCTAssertTrue(message.contains("no picture"), "the reel diagnostic must be what stays: \(message)")
    }

    // MARK: A re-read belongs to the load it was asked on
    //
    // A re-read is asked here with a channel count the load did not decode.
    // The routing may ask for another one once that sound is in, so what is
    // checked is which sound was ever loaded, not where the count ends.

    private func otherCount(than decoded: Int) -> Int { decoded == 6 ? 4 : 6 }

    /// Every sound the transport was handed, in order.
    private func recordLoads(of model: AlphaDCPModel) -> (AnyCancellable, () -> [URL]) {
        var loads: [URL] = []
        let watch = model.$referenceMediaURL.dropFirst().compactMap { $0 }.sink { loads.append($0) }
        return (watch, { loads })
    }

    /// A re-read, then a reel edit reloading the same composition before it
    /// ends: the composition id is the same, the load is not. The old
    /// re-read's sound — the old reel list's — must not replace the new one.
    func testAReReadOvertakenByARestartOfTheSameCompositionLoadsNothing() async throws {
        let composition = try soundOnly(reels: 20, frames: 720)
        let model = AlphaDCPModel()
        defer { model.stopDCPPlayback() }
        try await open(composition, in: model)
        let count = otherCount(than: try XCTUnwrap(model.decodedSourceChannels))
        let (watch, loads) = recordLoads(of: model)
        defer { watch.cancel() }
        try XCTUnwrap(model.reextractAudio)(count)
        XCTAssertTrue(model.isReloadingAudio)

        model.startDCPPlayback(composition: composition, contentKeys: [:])
        try await waitFor { !model.isSoundPending }
        try await waitFor { !model.isReloadingAudio }
        // The restart cancels the re-read, so its sound may never be written:
        // what is checked is that no sound of its width was loaded.
        try await Task.sleep(nanoseconds: 1_000_000_000)
        let stale = loads().filter { $0.lastPathComponent.contains("-\(count)ch") }
        XCTAssertEqual(stale, [], "the overtaken re-read's sound was loaded")
        XCTAssertFalse(loads().isEmpty, "the restart loaded no sound")
    }

    /// The same re-read on the load it was asked on still swaps its sound in.
    func testAReReadOnTheCurrentLoadStillLoads() async throws {
        let composition = try soundOnly(reels: 2, frames: 720)
        let model = AlphaDCPModel()
        defer { model.stopDCPPlayback() }
        try await open(composition, in: model)
        let count = otherCount(than: try XCTUnwrap(model.decodedSourceChannels))
        let (watch, loads) = recordLoads(of: model)
        defer { watch.cancel() }
        try XCTUnwrap(model.reextractAudio)(count)
        try await waitFor {
            DCPMediaExtractor.cachedDiscreteAudioURL(for: composition, channelLimit: count)
                .map(loads().contains) ?? false
        }
        try await waitFor { !model.isReloadingAudio }
    }

    /// A re-read closure kept from before a restart does not start a re-read:
    /// `reloadAudio` raises `isReloadingAudio` and says so before anything
    /// else, and neither happens.
    func testAStaleReReadClosureDoesNotCallReloadAudio() async throws {
        let composition = try soundOnly(reels: 2, frames: 720)
        let model = AlphaDCPModel()
        defer { model.stopDCPPlayback() }
        try await open(composition, in: model)
        let count = otherCount(than: try XCTUnwrap(model.decodedSourceChannels))
        let stale = try XCTUnwrap(model.reextractAudio)
        model.startDCPPlayback(composition: composition, contentKeys: [:])
        let message = model.message
        stale(count)
        XCTAssertFalse(model.isReloadingAudio, "a stale closure called reloadAudio")
        XCTAssertEqual(model.message, message)
        try await waitFor { !model.isSoundPending }
    }

    /// A file loaded in place of the package's sound ends the load too: a
    /// re-read still running must not put the package's sound back.
    func testAReReadOvertakenByLoadVideoLoadsNothing() async throws {
        let composition = try soundOnly(reels: 20, frames: 720)
        let model = AlphaDCPModel()
        defer { model.stopDCPPlayback() }
        let document = AlphaDCPDocument(store: DCPProjectStore(project: DCPProject(title: "t")), model: model)
        try await open(composition, in: model)
        let loaded = try XCTUnwrap(model.referenceMediaURL)
        let count = otherCount(than: try XCTUnwrap(model.decodedSourceChannels))
        try XCTUnwrap(model.reextractAudio)(count)
        document.loadVideo(from: loaded)
        try await waitFor { !model.isReloadingAudio }
        XCTAssertEqual(model.referenceMediaURL, loaded)
    }

    // MARK: A restart owns Read All Channels at once

    /// Re-read, then a reel edit: the old re-read's own extractor is cancelled
    /// (a cancelled extractor refuses any further run: that is the spy), the
    /// flag is down at once, the new load's sound still comes in — its
    /// extractor was not the one cancelled — and the old re-read's failure
    /// says nothing.
    func testARestartEndsTheRunningReReadAtOnce() async throws {
        let composition = try soundOnly(reels: 20, frames: 720)
        let model = AlphaDCPModel()
        defer { model.stopDCPPlayback() }
        try await open(composition, in: model)
        var messages: [String] = []
        let watch = model.$message.compactMap { $0 }.sink { messages.append($0) }
        defer { watch.cancel() }
        try XCTUnwrap(model.reextractAudio)(otherCount(than: try XCTUnwrap(model.decodedSourceChannels)))
        let old = try XCTUnwrap(model.soundReRead?.extractor)

        model.startDCPPlayback(composition: composition, contentKeys: [:])
        XCTAssertFalse(model.isReloadingAudio, "Read All Channels still busy with the old load's re-read")
        XCTAssertFalse(model.monitorSolo.isReadingChannels)
        XCTAssertNil(model.soundReRead)
        XCTAssertThrowsError(try old.extractDiscreteAudio(composition: composition, channelLimit: 3)) {
            guard case DCPMediaExtractor.ExtractError.cancelled = $0 else {
                return XCTFail("the old re-read's extractor was not cancelled: \($0)")
            }
        }
        try await waitFor { !model.isSoundPending }
        XCTAssertNotNil(model.reextractAudio, "the new load's sound did not come in")
        try await Task.sleep(nanoseconds: 1_000_000_000)
        XCTAssertFalse(messages.contains { $0.contains("Couldn't extract") },
                       "a stale re-read's failure was said: \(messages)")
    }

    /// A routing that needs more channels than the re-read under way reads
    /// is refused while it runs; when it ends, it gets its own re-read.
    func testARoutingChangedDuringAReReadIsHonouredWhenItEnds() async throws {
        let composition = try soundOnly(reels: 4, frames: 720)
        let model = AlphaDCPModel()
        defer { model.stopDCPPlayback() }
        try await open(composition, in: model)
        let required = model.requiredSourceChannels(packageChannels: 6)
        try XCTSkipIf(required < 2, "this Mac's routing needs a single channel")
        let (watch, loads) = recordLoads(of: model)
        defer { watch.cancel() }
        try XCTUnwrap(model.reextractAudio)(required - 1)
        // The routing's own re-read, asked while that one runs: refused.
        try XCTUnwrap(model.reextractAudio)(required)
        try await waitFor {
            guard let narrow = DCPMediaExtractor.cachedDiscreteAudioURL(for: composition, channelLimit: required - 1),
                  let full = DCPMediaExtractor.cachedDiscreteAudioURL(for: composition, channelLimit: required),
                  let at = loads().firstIndex(of: narrow) else { return false }
            return loads()[(at + 1)...].contains(full)
        }
        try await waitFor { !model.isReloadingAudio }
        XCTAssertEqual(model.decodedSourceChannels, required)
    }
}
