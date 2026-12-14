//
//  AlphaDCPModel+Playback.swift
//
//  Picture playback and the transport: bringing a composition up (audio
//  first, picture attached as a follower), tearing it down, the monitoring
//  colour observer, audio-device routing, the playback-statistics sampler,
//  and handing a composition's timebase to the engine.
//
//  Split out of AlphaDCPApp.swift, which held the whole model in one body.
//  The stored properties these read and write stay in the class there: Swift
//  does not allow stored properties in an extension.
//

import SwiftUI
import AppKit
import UniformTypeIdentifiers
import AlphaSubCore
import AlphaSubDCPRead
import AlphaSubDCPWrite
import AlphaSubFormats
import AlphaSubDCPNaming
import AlphaSubDCPPlayback
import AlphaSubVideo
import Combine
import AlphaDCPKit
import AlphaDCPValidation
import AlphaSubUI
import AlphaSubRender

extension AlphaDCPModel {

    /// Pushes every change of the monitoring colour preferences into the live
    /// picture source.
    ///
    /// `objectWillChange` fires for every property on the settings object, not
    /// just the colour ones, so this deliberately does no filtering here — the
    /// frame source compares the assembled treatment and ignores a value it is
    /// already using, which is the only comparison that can be right (the audio
    /// gain moving must not flush a warm frame cache).
    ///
    /// `receive(on:)` matters: `objectWillChange` fires BEFORE the property is
    /// written, so reading `colorTreatment` synchronously would collect the old
    /// value and the picture would lag one change behind.
    private func observeMonitoringColor(for player: DCPPlayer) {
        let settings = DCPMonitoringSettings.shared
        colorObserver = settings.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak player] _ in
                player?.setColorTreatment(settings.colorTreatment)
            }
    }

    /// Reload the playing CPL after one of its reels' assets changed, so the
    /// operator sees the fresh picture/sound without pressing Play again.
    ///
    /// No-op for any composition that is not the one in the player: editing
    /// CPL 2 while CPL 1 is on screen must not yank CPL 1 off. The playhead
    /// is queued across the reload — the load resets the transport, and the
    /// frame the operator was looking at is usually exactly the one whose
    /// replacement they just assigned. Audio comes back from the extractor's
    /// cache when nothing that shapes it changed; the cache is keyed on the
    /// reels' sound windows AND their durations, so a picture swap that
    /// re-lengthens a reel does re-extract — the sound has to be re-padded to
    /// the reel or every later reel plays at the wrong time.
    func reloadCompositionPlaybackIfPlaying(_ compositionID: UUID) {
        guard playingCompositionID == compositionID, let store,
              let composition = store.project.compositions
                  .first(where: { $0.uuid == compositionID })
        else { return }
        queueSeek(playbackEngine.currentTime)
        startDCPPlayback(composition: composition)
    }

    /// Starts sampling for a preference restored at launch. `didSet` cannot do
    /// it — it does not fire for the value a property is initialised with — so
    /// the player view calls this when it appears.
    func resumePlaybackStatsIfEnabled() {
        if showPlaybackStats { startPlaybackStatsSampling() }
    }

    func startPlaybackStatsSampling() {
        guard playbackStatsTimer == nil else { return }
        playbackStatsMeter.reset()
        // 2 Hz: fast enough to watch a queue drain, slow enough that the
        // sampling itself never shows up in what is being measured.
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.samplePlaybackStats() }
        }
        RunLoop.main.add(timer, forMode: .common)
        playbackStatsTimer = timer
    }

    func stopPlaybackStatsSampling() {
        playbackStatsTimer?.invalidate()
        playbackStatsTimer = nil
        playbackStatsMeter.reset()
        playbackStats = PlaybackStats()
    }

    private func samplePlaybackStats() {
        let picture = dcpPicture?.frameTotals
        let streaming = deckLink.isStreaming
        let output = streaming ? deckLink.frameTotals : nil
        let sample = PlaybackStatsSample(
            presentedFrames: picture?.presented,
            droppedFrames: picture?.dropped ?? 0,
            outputFrames: output?.delivered,
            outputDroppedFrames: output?.dropped ?? 0,
            bufferedFrames: streaming ? deckLink.bufferedVideoFrameCount : nil,
            expectedFPS: dcpPicture?.fps ?? 0)
        playbackStats = playbackStatsMeter.update(sample, at: ProcessInfo.processInfo.systemUptime)
    }

    /// Open a composition for playback: audio first, then picture.
    ///
    /// The order matters. The extracted WAV is the master clock, so loading it
    /// first makes the transport, duration and waveform usable within seconds
    /// — long before the frame index over a feature's picture MXFs is built.
    /// Picture then attaches as a follower and appears when it is ready.
    func startDCPPlayback(composition: DCPComposition,
                          contentKeys keys: [UUID: Data]? = nil) {
        let keys = keys ?? contentKeys
        playingCompositionID = composition.uuid

        // Carry the reel number and file name alongside each entry. A reel
        // whose picture won't open is the single most common way playback
        // fails — a reel added by hand, a VF whose picture was never assigned,
        // an encrypted package opened without its KDM — and "no JPEG 2000
        // frames were found in the MXF" with no reel and no file name attached
        // is not something anyone can act on.
        /// Opening the picture either yields a frame source or a reason,
        /// carried as plain text because the reason is assembled from the reel
        /// number and file name rather than thrown by any one call.
        enum PictureOpen {
            case success(DCPFrameSource)
            case failure(String)
        }

        struct PictureEntry {
            let reelNumber: Int
            /// The picture track file, or nil for a linked video (`linked`).
            let url: URL?
            let key: Data?
            /// A linked video: it has no track file until the DCP is exported,
            /// and plays until then through the export's own conversion
            /// (DCPLinkedPictureProvider).
            let linked: DCPPictureSource?
            /// The reel's window into the file. The composition, not the file,
            /// decides what a reel plays: assigning a longer asset in the reel
            /// editor trims it to the reel rather than lengthening the reel, so
            /// playing the whole MXF would put every later reel — and all of
            /// its sound — at the wrong time on the timeline.
            let entryPoint: Int
            let duration: Int
            var name: String { linked?.name ?? url?.lastPathComponent ?? "?" }
        }

        var entries: [PictureEntry] = []
        var reelsMissingPicture: [Int] = []
        for (index, reel) in composition.reels.enumerated() {
            if let sourceID = reel.pictureSourceID {
                guard let source = store?.project.pictureSources?.first(where: { $0.id == sourceID }) else {
                    reelsMissingPicture.append(index + 1)
                    continue
                }
                entries.append(PictureEntry(reelNumber: index + 1, url: nil, key: nil, linked: source,
                                            entryPoint: reel.picture?.entryPoint ?? 0,
                                            duration: reel.durationEditUnits))
                continue
            }
            guard let picture = reel.picture, let path = picture.filePath, !path.isEmpty else {
                reelsMissingPicture.append(index + 1)
                continue
            }
            entries.append(PictureEntry(reelNumber: index + 1,
                                        url: URL(fileURLWithPath: path),
                                        key: picture.keyID.flatMap { keys[$0] },
                                        linked: nil,
                                        entryPoint: picture.entryPoint,
                                        duration: reel.durationEditUnits))
        }

        let extractor = DCPMediaExtractor()
        extractor.contentKeys = keys
        // How many of the package's channels to decode is decided once the
        // sound to play is known (below): as many as the routings listen to.
        // Every channel stays apart in the file — the routing, including a
        // stereo fold, is applied while playing (AlphaDCPModel+AudioRouting).
        // The colour treatment the source STARTS with. Unlike the decode-thread
        // count this is not frozen for the life of the composition: changing it
        // in Preferences pushes a new treatment into the live source (see
        // `observeMonitoringColor`), because a colour control that only takes
        // effect on the next open is one an operator reports as doing nothing.
        let treatment = DCPMonitoringSettings.shared.colorTreatment
        let fps = composition.editRate
        let isEncrypted = composition.reels.contains { $0.picture?.keyID != nil }

        // Linked sound sources are heard through a preview of each (see below).
        // Said up front when one has to be written: a feature's first preview
        // is minutes, and a silent wait reads as a hang.
        let projectSnapshot = store?.project
        if let projectSnapshot, DCPSourcePreview.needsWriting(composition, project: projectSnapshot) {
            show(String(localized: "Preparing the linked sound for playback — the first time takes a while for a feature."),
                 duration: 30)
        }

        playbackTask?.cancel()
        // Take the OLD picture down before opening the new one.
        //
        // `dcpPicture` used to be replaced only on success, at the end of a
        // task that takes seconds over a feature — so importing a package left
        // the previous DCP on screen, following the new one's clock, for as
        // long as the index took. And when the new picture could not be opened
        // at all (no picture assigned, a missing key, a VF whose OV is absent)
        // it stayed there indefinitely: the operator was looking at one film
        // while the app believed it had loaded another.
        tearDownPicture()
        isOpeningPicture = true
        playbackEngine.frameRate = FrameRate.closest(to: fps)
        // Without this the reel-local badge has nothing to resolve against and
        // silently shows nothing at all — which reads as "this build has no
        // reel timecode" rather than "the boundaries were never handed over".
        syncPlaybackTimebase(boundaries: document?.dcpReelBoundaries ?? [])

        playbackTask = Task { [weak self] in
            defer { Task { @MainActor [weak self] in self?.isOpeningPicture = false } }

            // 0. Picture opens CONCURRENTLY with audio, not after it.
            //
            //    These two do not need each other, and they used to be
            //    sequential — so the transport, which is what the operator
            //    reaches for first, waited on the picture index. That was the
            //    right order back when the index took twenty minutes over a
            //    network, in the sense that nothing was going to feel quick
            //    anyway; now that the index is three reads, the serialisation
            //    is most of what is left.
            //
            //    Started before the audio await so the two overlap. Whichever
            //    finishes first is used first: audio loads the moment it is
            //    ready, picture attaches when it is.
            let decoderAvailable = GrokDecoder().isAvailable
            let pictureTask: Task<PictureOpen, Never>? =
                // Grok is needed only for reels that are track files; a
                // composition of linked videos plays without it.
                (entries.isEmpty || (!decoderAvailable && entries.contains { $0.linked == nil })) ? nil
                : Task.detached(priority: .userInitiated) { () -> PictureOpen in
                    var segments: [DCPFrameSource.PictureSegment] = []
                    for entry in entries {
                        do {
                            if let linked = entry.linked {
                                segments.append(DCPFrameSource.PictureSegment(
                                    provider: try DCPLinkedPictureProvider(source: linked,
                                                                           rate: Int(fps.rounded())),
                                    entryPoint: entry.entryPoint,
                                    duration: entry.duration > 0 ? entry.duration : nil))
                                continue
                            }
                            guard let url = entry.url else { continue }
                            segments.append(DCPFrameSource.PictureSegment(
                                reader: try MXFPictureReader(url: url,
                                                             pictureKey: entry.key),
                                pictureKey: entry.key,
                                entryPoint: entry.entryPoint,
                                duration: entry.duration > 0 ? entry.duration : nil))
                        } catch {
                            let reelText = "\(entry.reelNumber)"
                            return .failure(String(localized: "Reel \(reelText) — \(entry.name): \(error.localizedDescription)"))
                        }
                    }
                    do {
                        // Playback deliberately runs below the core count; see
                        // DCPDecodePolicy. Read once, here, so a change takes
                        // effect on the next composition rather than mid-reel.
                        let threads = DCPDecodePolicy.playbackConcurrency(
                            stored: UserDefaults.standard.object(forKey: Self.decodeThreadsKey) as? Int,
                            cores: ProcessInfo.processInfo.activeProcessorCount,
                            automaticValue: DCPFrameSource.defaultConcurrency)
                        // A linked video's frames are full-size 2K rather than a
                        // reduced decode: fewer of them fit the same memory.
                        let capacity = DCPDecodePolicy.cacheCapacity(forConcurrency: threads)
                        return .success(try DCPFrameSource(
                            segments: segments,
                            cacheCapacity: entries.contains { $0.linked != nil } ? min(capacity, 48) : capacity,
                            maxConcurrentDecodes: threads,
                            treatment: treatment,
                            editRate: fps))
                    } catch {
                        return .failure(error.localizedDescription)
                    }
                }

            // 1. Audio → the master clock. A composition with no sound is
            //    legal, so a failure here is reported but not fatal: picture
            //    can still be stepped, it just has no transport to follow.
            do {
                // Linked sound sources have no track file until export, so
                // their reels are read through a preview of each source
                // (DCPSourcePreview): the export's own writer and channel
                // order, written once per source and windowed per reel.
                var audible = composition
                if let projectSnapshot, DCPSourcePreview.needsPreview(composition) {
                    audible = try await Task.detached(priority: .userInitiated) {
                        try DCPSourcePreview.playable(composition, project: projectSnapshot)
                    }.value
                }
                let packageChannels = await Task.detached(priority: .userInitiated) {
                    AlphaDCPModel.soundChannelCount(of: audible)
                }.value
                let limit = await MainActor.run { () -> Int? in
                    packageChannels.flatMap { self?.requiredSourceChannels(packageChannels: $0) }
                }
                let wav = try await Self.discreteAudio(of: audible, channels: limit, extractor: extractor)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard let self else { return }
                    self.playingPackageChannels = packageChannels
                    self.decodedSourceChannels = limit ?? packageChannels
                    self.reextractAudio = { [weak self] channels in
                        self?.reloadAudio(of: audible, channels: channels, extractor: extractor)
                    }
                    self.loadReferenceMedia(from: wav)
                }
            } catch {
                await MainActor.run {
                    self?.show(String(localized: "Couldn't extract this DCP's audio (\(error.localizedDescription))."), duration: 8)
                }
            }

            guard !Task.isCancelled else { pictureTask?.cancel(); return }

            // 2. Picture. Each reader was opened individually so a failure can
            //    name the reel and the file. Playback is still all-or-nothing:
            //    dropping a bad segment would shift every frame after it, and
            //    picture silently out of sync with sound is far worse in a
            //    mastering tool than picture that refuses to open and says why.
            guard let pictureTask else {
                await MainActor.run {
                    guard entries.isEmpty else {
                        self?.show(String(localized: "The bundled JPEG 2000 decoder is unavailable, so DCP picture can't be played."), duration: 8)
                        return
                    }
                    // Two whole sentences rather than a concatenation with a
                    // ternary inside it: an interpolated ternary has no single
                    // localizable key, and a string built by `+` is invisible
                    // to the extractor entirely, so it would stay English.
                    let list = reelsMissingPicture.map(String.init).joined(separator: ", ")
                    let text = reelsMissingPicture.isEmpty
                        ? String(localized: "This composition has no picture to play.")
                        : (reelsMissingPicture.count == 1
                           ? String(localized: "Reel \(list) has no picture file assigned. Assign a picture MXF from Assets.")
                           : String(localized: "Reels \(list) have no picture file assigned. Assign a picture MXF from Assets."))
                    self?.show(text, duration: 8)
                }
                return
            }
            let opened = await pictureTask.value

            guard !Task.isCancelled else { return }

            switch opened {
            case .success(let source):
                await MainActor.run {
                    guard let self else { return }
                    let player = DCPPlayer(source: source, fps: fps)
                    // Read the LIVE AVPlayer time off-main rather than the
                    // main-updated @Published currentTime: the display loop
                    // runs on its own queue at frame rate, and routing it
                    // through the main actor would make picture lag audio by
                    // however long the main actor is busy.
                    let engine = self.playbackEngine
                    player.externalClock = {
                        guard let av = engine.playerView else { return (0, false) }
                        let t = av.currentTime().seconds
                        return (t.isFinite ? t : 0, av.rate != 0)
                    }
                    // The same clock as a timebase, so forward playback hands
                    // the screen each frame ahead of time and it goes up at
                    // the refresh that matches the sound, not at the next
                    // tick of a timer.
                    player.externalTimebase = { engine.playerView?.currentItem?.timebase }
                    // …and the return leg: the overlay draws the cue for the
                    // frame that actually reached the screen, so a jump or a
                    // scrub moves picture and subtitle together instead of
                    // changing the cue a decode ahead of the picture.
                    player.onFramePresented = { [weak engine] t in
                        engine?.notePresentedPicture(time: t)
                    }
                    self.dcpPicture = player
                    self.observeMonitoringColor(for: player)
                    // The player is rebuilt on every playback start, so the
                    // frame tap has to be re-attached each time or SDI output
                    // goes quiet after the first CPL.
                    self.deckLink.preferredFPS = fps
                    // The card draws its own copy of the subtitles at output
                    // resolution, from a snapshot: give it one now, and a clock
                    // to resolve it against. AVPlayer's time is thread-safe;
                    // the model's @Published mirror is not.
                    self.refreshDeckLinkSubtitles()
                    // Sampled inside the frame, as the on-screen overlay is
                    // (`reelOverlayTime`): the reference monitor must not drop
                    // a cue the viewer shows.
                    let overlayRate = fps
                    self.deckLink.setClock { [weak engine] in
                        guard let t = engine?.playerView?.currentTime().seconds, t.isFinite else {
                            return 0
                        }
                        return reelOverlayTime(t, editRate: overlayRate)
                    }
                    // The engine plays the DCP's extracted WAV; SDI takes its
                    // sound from that tap so picture and audio share the card's
                    // clock instead of running on two.
                    self.deckLink.engine = self.playbackEngine
                    self.deckLink.attach(to: player)
                }

            case .failure(let reason):
                await MainActor.run {
                    // ffmpeg cannot decrypt essence, so an encrypted package
                    // has no proxy fallback — say so, rather than leaving the
                    // user to conclude the app is broken.
                    self?.show(isEncrypted
                        ? String(localized: "Encrypted DCP picture couldn't be played. \(reason) Audio still works.")
                        : String(localized: "DCP picture couldn't be played. \(reason)"), duration: 8)
                }
            }
        }
    }

    /// The composition's sound with its first `channels` channels kept apart
    /// (all of them when nil), from the cache when it is there.
    nonisolated static func discreteAudio(of composition: DCPComposition, channels: Int?,
                                          extractor: DCPMediaExtractor) async throws -> URL {
        if let cached = DCPMediaExtractor.cachedDiscreteAudioURL(for: composition, channelLimit: channels) {
            return cached
        }
        return try await Task.detached(priority: .userInitiated) {
            try extractor.extractDiscreteAudio(composition: composition, channelLimit: channels)
        }.value
    }

    /// Reads the sound again with `channels` channels and swaps it in at the
    /// same position: a routing now listens to a channel that was not decoded.
    func reloadAudio(of composition: DCPComposition, channels: Int, extractor: DCPMediaExtractor) {
        guard !isReloadingAudio else { return }
        isReloadingAudio = true
        let compositionID = playingCompositionID
        let channelCount = channels
        show(String(localized: "Reading the sound again with \(channelCount) channels for the new routing…"), duration: 6)
        Task { [weak self] in
            defer { Task { @MainActor [weak self] in self?.isReloadingAudio = false } }
            do {
                let wav = try await Self.discreteAudio(of: composition, channels: channels, extractor: extractor)
                await MainActor.run {
                    guard let self, self.playingCompositionID == compositionID else { return }
                    let position = self.playbackEngine.currentTime
                    let wasPlaying = self.playbackEngine.direction != .paused
                    self.decodedSourceChannels = channels
                    self.loadReferenceMedia(from: wav, seekingTo: position, resume: wasPlaying)
                }
            } catch {
                await MainActor.run {
                    self?.show(String(localized: "Couldn't extract this DCP's audio (\(error.localizedDescription))."), duration: 8)
                }
            }
        }
    }

    func stopDCPPlayback() {
        playbackTask?.cancel()
        playbackTask = nil
        playingCompositionID = nil
        tearDownPicture()
        isOpeningPicture = false
    }

    /// Releases the picture pipeline: the player, its SDI tap and the colour
    /// observer that feeds it. Shared by `stopDCPPlayback` and by the start of
    /// every open, because "show nothing yet" and "show nothing any more" are
    /// the same state and the difference between them is not the operator's
    /// problem to work out from a stale frame.
    func tearDownPicture() {
        deckLink.attach(to: nil)
        dcpPicture = nil
        colorObserver = nil
    }

    /// Point the transport at the DCP's extracted audio (or a proxy). The
    /// engine is the master clock in both cases; picture follows it.
    func loadReferenceMedia(from url: URL, seekingTo seconds: Double? = nil, resume: Bool = false) {
        referenceMediaURL = url
        let target = seconds ?? pendingSeek
        pendingSeek = nil
        Task {
            await playbackEngine.load(url: url)
            applyAudioOutputDevice()
            applyAudioRouting()
            // After the load, never before: `load` resets the transport, so a
            // seek issued while the previous CPL was still mounted lands on
            // media that is about to be replaced.
            if let target { playbackEngine.seek(to: target) }
            if resume { playbackEngine.play() }
            // The card is still holding sound from the media just replaced, and
            // in continuous mode it will play it out under the new picture.
            deckLink.reprime()
        }
    }

    /// Hold a seek until the next media load applies it.
    func queueSeek(_ seconds: Double) { pendingSeek = seconds }

    /// Route monitoring audio to the interface chosen in Preferences.
    ///
    /// Applied after every load as well as when the choice changes: AVPlayer
    /// keeps the routing per instance, and a device that was unplugged since
    /// it was chosen must fall back to the system default rather than leave
    /// the player pointed at hardware that is not there — that produces
    /// silence with no error, which reads as "playback is broken".
    func applyAudioOutputDevice() {
        guard let player = playbackEngine.playerView else { return }
        let uid = DCPMonitoringSettings.shared.audioOutputDeviceUID
        player.audioOutputDeviceUniqueID =
            uid.flatMap { DCPAudioDevices.isAvailable($0) ? $0 : nil }
    }

    /// Hand the composition's timebase to the transport.
    ///
    /// The FRAME RATE matters as much as the boundaries and was previously set
    /// only when playback started. `PlaybackEngine` defaults to 25 fps, so a
    /// 24 fps DCP that had been opened but not played stepped by 1/25 s while a
    /// frame is 1/24 s: steps landed short of a frame boundary, the same frame
    /// came up twice, and the reel-local readout drifted against the
    /// composition one. Set it wherever the composition is known.
    func syncPlaybackTimebase(boundaries: [(start: Double, end: Double, index: Int)],
                              editRate: Double? = nil) {
        if let editRate, editRate > 0 {
            playbackEngine.frameRate = FrameRate.closest(to: editRate)
        }
        playbackEngine.reelBoundaries = boundaries.map { ($0.start, $0.end) }
    }

    /// Adopt a composition's timebase without opening its picture — called
    /// when the selection changes, so stepping and the timecode readouts are
    /// correct before anything is played.
    func adoptTimebase(of composition: DCPComposition?) {
        guard let composition else { return }
        syncPlaybackTimebase(boundaries: document?.dcpReelBoundaries ?? [],
                             editRate: composition.editRate)
    }
}
