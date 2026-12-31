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
import AVFoundation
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
        // The CPL in view, edited while another one's media is open — a copy
        // of the open CPL given its own picture, say: the player follows it
        // now that the two no longer play the same thing.
        // So is a CPL in view that the player was emptied for (a new, empty
        // CPL given its first picture).
        if playingCompositionID != nil || emptiedByFollow != nil,
           playingCompositionID != compositionID,
           selectedCompositionID == compositionID {
            followSelectedComposition()
            return
        }
        guard playingCompositionID == compositionID, let store,
              let composition = store.project.compositions
                  .first(where: { $0.uuid == compositionID })
        else { return }
        // Left with nothing to play (an undo back to a new, empty CPL): the
        // player is emptied as for an empty CPL selected, with no error, and
        // remembers it — media given again opens it where it was.
        let media = PlaybackMedia(composition)
        if media.isEmpty {
            emptyPlayer(remembering: (compositionID, pendingSeek ?? playbackEngine.currentTime))
            return
        }
        // Shortened under the playhead: its last frame, and no playing on
        // from there.
        let playhead = media.playhead(for: playbackEngine.currentTime)
        queueSeek(playhead.seconds)
        startDCPPlayback(composition: composition)
        if playhead.atEnd { resumesWhenSoundIsIn = false }
    }

    /// The player follows the CPL in view (cobaltfilms/AlphaDCP#46).
    ///
    /// Selecting another CPL — its tab, its row in the Composition list, a
    /// subtitle bound to it — moved the subtitles, markers and timeline to it
    /// but left the picture and sound of the one opened before: with one
    /// picture asset per CPL, the preview never changed. Called when the
    /// selection changes. Only once something has been opened (nothing is
    /// opened by a selection alone), and not when the two play the very same
    /// media: then the transport carries on untouched, as it did.
    ///
    /// A new load like any other — the transport stops, the picture is held
    /// by its gate until the new sound is in — at the same playhead, and it
    /// plays on once the sound is in if it was playing. A playhead past the
    /// new CPL's end is put on its last frame, paused there.
    ///
    /// The rule: the player shows the CPL in view or says plainly why it
    /// cannot — never another CPL's picture or sound under its tab.
    ///   * Nothing to play (a new, empty CPL): the player is emptied to its
    ///     idle state, without an error — an empty CPL is not a fault.
    ///   * A key missing: emptied too, and said once per CPL — no load that is
    ///     known to fail, and no new warning on every visit to its tab.
    ///   * No sound of its own: it opens like any other, on a silent
    ///     transport of its own length (`loadSilentTransport`) — never on the
    ///     previous CPL's sound.
    /// Emptied, the player remembers what was open and where
    /// (`emptiedByFollow`): back on that CPL, or on a CPL that has since been
    /// given media, it opens again at that playhead, paused.
    func followSelectedComposition() {
        guard let store, let selected = selectedCompositionID,
              let open = playingCompositionID ?? emptiedByFollow?.compositionID,
              let composition = store.project.compositions.first(where: { $0.uuid == selected })
        else { return }
        let isOpen = playingCompositionID != nil
        let media = PlaybackMedia(composition)
        if isOpen, selected == open
            || store.project.compositions.first(where: { $0.uuid == open }).map(PlaybackMedia.init) == media {
            // The same media, kept mounted — but why it has no sound is the
            // CPL in view's to say: a VF without its sound and a picture-only
            // CPL can share one picture, and the open one stays the first.
            if silentTransport != nil { silentTransport = SilentTransportReason(of: composition) }
            return
        }
        // Read before anything is emptied: an unload puts the transport at 0.
        let target = isOpen ? (pendingSeek ?? playbackEngine.currentTime) : (emptiedByFollow?.playhead ?? 0)
        guard !media.isEmpty else {
            if isOpen { emptyPlayer(remembering: (open, target)) }
            return
        }
        if case .locked = encryptionState(of: composition) {
            if isOpen { emptyPlayer(remembering: (open, target)) }
            if lockedCompositionsNoted.insert(composition.uuid).inserted {
                warn(String(localized: "This CPL is encrypted and its key is not loaded. File ▸ Import Content Keys… unlocks it."),
                     duration: 8)
            }
            return
        }
        let playhead = media.playhead(for: target)
        queueSeek(playhead.seconds)
        // Reopened after the player was emptied: paused, whatever the
        // transport said meanwhile. Only a change between two open CPLs plays on.
        startDCPPlayback(composition: composition, playsOnIfPlaying: isOpen && !playhead.atEnd)
    }

    /// A project just opened or created: its first CPL opens by itself, paused
    /// on its first frame — nobody has to press "Play This CPL" for it. The
    /// previous project's sound is taken out of the transport first, and a CPL
    /// with nothing to play, or locked, is remembered: given media or its key,
    /// it opens (`followSelectedComposition`). Importing a DCP does its own,
    /// through `openComposition`.
    func showOpenedProject() {
        guard let first = store?.project.compositions.first else {
            emptyPlayer(remembering: nil)
            return
        }
        selectedCompositionID = first.uuid
        emptyPlayer(remembering: (first.uuid, 0))
        followSelectedComposition()
    }

    /// The player with nothing in it: no picture, no sound, the transport at
    /// zero. What it is before anything was opened. `remembering` is what to
    /// open again later (`emptiedByFollow`).
    func emptyPlayer(remembering open: (compositionID: UUID, playhead: Double)?) {
        stopDCPPlayback()
        resumesWhenSoundIsIn = false
        pendingSeek = nil
        playbackEngine.unload()
        referenceMediaURL = nil
        silentTransport = nil
        // No sound: no routed output, the meters at rest, nothing to solo.
        playingPackageChannels = nil
        decodedSourceChannels = nil
        reextractAudio = nil
        applyAudioRouting()
        // As after any change of media: the card must not play out the sound
        // it still holds from the media just taken out.
        deckLink.reprime()
        emptiedByFollow = open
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
                          contentKeys keys: [UUID: Data]? = nil,
                          playsOnIfPlaying: Bool = false) {
        commitPendingEdits()
        let keys = keys ?? contentKeys
        // A reload of the composition on screen (an asset swapped, a key
        // unlocked) is not the operator stopping it: if it was playing, it
        // plays again once its new sound is in.
        let isReload = playingCompositionID == composition.uuid
        // Playing, or about to: a load still waiting for its sound will play
        // on (`resumesWhenSoundIsIn`), and replacing it must not lose that —
        // A→B→A while playing ended paused. Read before it is reset below;
        // only `soundWaitEnded` and the operator's pause lower it.
        let wasPlaying = playbackEngine.direction != .paused || resumesWhenSoundIsIn
        // A solo is for what it was set on: another composition clears it,
        // the same one reloaded after a reel edit keeps it.
        monitorSolo.follow(composition.uuid)
        playingCompositionID = composition.uuid
        emptiedByFollow = nil
        // The previous composition's re-read goes with it: it would otherwise
        // run under this id and load its sound under this picture. Its channel
        // counts stay until the new sound replaces them: that sound is still
        // the one loaded and heard until then.
        reextractAudio = nil
        // A re-read still running is the previous load's: it stops, and Read
        // All Channels is this load's at once.
        endSoundReRead()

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
        // Asked off the main thread: the previews may be on a chosen scratch
        // disk, and a hung share must not freeze the window (#32).
        let projectSnapshot = store?.project

        playbackTask?.cancel()
        // Stop the transport first. It still holds the previous media until
        // the new sound is loaded, and AVPlayer keeps its rate across a change
        // of item: left running, the previous sound plays under the new
        // picture and the new sound then starts by itself, with the transport
        // saying it is paused. A reload resumes afterwards (see below).
        resumesWhenSoundIsIn = (isReload || playsOnIfPlaying) && wasPlaying
        if playbackEngine.direction != .paused || (playbackEngine.playerView?.rate ?? 0) != 0 {
            playbackEngine.pause()
        }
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

        // The picture goes up as soon as it is open, parked here, and follows
        // the transport once this composition's sound is loaded into it: see
        // PictureClockGate. `loadReferenceMedia` seeks to the same position.
        let clockGate = PictureClockGate(heldAt: pendingSeek ?? 0)
        pictureClockGate = clockGate
        isSoundPending = true
        // Published only for a real wait — a linked sound's preview to write,
        // or (below) an extraction: see `isWaitingForSound`.
        // A linked sound's preview is known to need writing only once the
        // check, asked off the main thread, comes back.
        if isWaitingForSound { isWaitingForSound = false }
        if let projectSnapshot, DCPSourcePreview.needsPreview(composition) {
            watchLinkedSound(for: clockGate) {
                DCPSourcePreview.needsWriting(composition, project: projectSnapshot)
            }
        }

        playbackTask = Task { [weak self] in
            defer { Task { @MainActor [weak self] in self?.isOpeningPicture = false } }
            // Cancelled — another composition, or Stop — the gate is let go and
            // the wait ends, whatever step it was at.
            defer {
                if Task.isCancelled {
                    clockGate.follow()
                    Task { @MainActor [weak self] in self?.soundWaitEnded(for: clockGate) }
                }
            }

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

            // 1. Picture, attached the moment it is open — not after the sound.
            //
            //    It used to wait for step 2, which for a feature is the whole
            //    soundtrack read and decoded (GitHub issue
            //    cobaltfilms/AlphaDCP#3): the index and the first frame take a
            //    tenth of a second, the sound many seconds. It is held at the
            //    playhead until the sound is in the transport (PictureClockGate),
            //    so it never moves without its own sound.
            @MainActor func attachPicture() async {
                // The picture is up, or has said why not: the spinner goes,
                // whether or not the sound is still being read.
                defer { self?.isOpeningPicture = false }
                // Each reader was opened individually so a failure can name
                // the reel and the file. Playback is still all-or-nothing:
                // dropping a bad segment would shift every frame after it, and
                // picture silently out of sync with sound is far worse in a
                // mastering tool than picture that refuses to open and says why.
                guard let pictureTask else {
                    await MainActor.run {
                        guard entries.isEmpty else {
                            self?.warn(String(localized: "The bundled JPEG 2000 decoder is unavailable, so DCP picture can't be played."), duration: 8)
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
                        self?.warn(text, duration: 8)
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
                        //
                        // Parked by the gate until this composition's sound is
                        // in the transport: until then the AVPlayer holds the
                        // previous media, or none.
                        let engine = self.playbackEngine
                        player.externalClock = {
                            clockGate.clock {
                                guard let av = engine.playerView else { return (0, false) }
                                let t = av.currentTime().seconds
                                return (t.isFinite ? t : 0, av.rate != 0)
                            }
                        }
                        // The same clock as a timebase, so forward playback hands
                        // the screen each frame ahead of time and it goes up at
                        // the refresh that matches the sound, not at the next
                        // tick of a timer.
                        player.externalTimebase = {
                            clockGate.heldTime == nil ? engine.playerView?.currentItem?.timebase : nil
                        }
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
                            if let held = clockGate.heldTime {
                                return reelOverlayTime(held, editRate: overlayRate)
                            }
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
                        self?.warn(isEncrypted
                            ? String(localized: "Encrypted DCP picture couldn't be played. \(reason) Audio still works.")
                            : String(localized: "DCP picture couldn't be played. \(reason)"), duration: 8)
                    }
                }
            }
            async let pictureAttached: Void = attachPicture()

            // This load's sound — or its silent transport — is in the
            // transport (or never went in: `mounted` false). The picture
            // follows the transport once the sound is in it and the seek to
            // the held position has landed: until then a freshly replaced item
            // reads 0, which the display loop would take for a jump to the
            // first frame.
            let tolerance = 1 / max(fps, 1)
            @MainActor func soundIsIn(_ mounted: Bool) {
                Task { @MainActor [weak self] in
                    guard let engine = self?.playbackEngine else { return }
                    await clockGate.follow(when: { engine.playerView?.currentTime().seconds },
                                           within: tolerance, timeout: 0.5)
                    guard let self, self.pictureClockGate === clockGate else { return }
                    let resume = self.resumesWhenSoundIsIn
                    self.soundWaitEnded(for: clockGate)
                    // Only now: the picture follows the clock it is
                    // about to play from.
                    // The host's resume, not the operator's Play: never
                    // a jump to the start (`PlaybackEngine.resume`).
                    // Not when this sound never went in (superseded by
                    // a re-read): what is mounted is not what it
                    // would resume. The wait is lowered all the same.
                    if resume, mounted { engine.resume() }
                }
            }

            // 2. Audio → the master clock. A composition with no sound of its
            //    own is legal: it gets a silent transport of its length. A
            //    sound that cannot be read is reported but not fatal: picture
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
                // An extraction is a real wait: the viewer says why the
                // transport does nothing for as long as it lasts
                // (`showsSoundReadingNotice`), without a timed message that
                // could hide a diagnostic. A cached sound never gets here.
                // Nothing to read for a composition with no sound of its own:
                // its silent transport is in at once.
                if PlaybackMedia(audible).hasSound,
                   DCPMediaExtractor.cachedDiscreteAudioURL(for: audible, channelLimit: limit) == nil {
                    await MainActor.run {
                        guard let self, self.pictureClockGate === clockGate else { return }
                        self.isWaitingForSound = true
                    }
                }
                let wav = try await Self.discreteAudio(of: audible, channels: limit, extractor: extractor)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard let self else { return }
                    self.playingPackageChannels = packageChannels
                    self.decodedSourceChannels = limit ?? packageChannels
                    // For this load only: the same composition reloaded (a
                    // reel edit) is another load, with another gate.
                    self.reextractAudio = { [weak self] channels in
                        guard let self, self.playingCompositionID == composition.uuid,
                              self.pictureClockGate === clockGate else { return }
                        self.reloadAudio(of: audible, channels: channels, extractor: extractor)
                    }
                    self.loadReferenceMedia(from: wav, then: soundIsIn)
                }
            } catch let outcome as DCPMediaExtractor.ExtractError where outcome.isNoSoundOfItsOwn {
                // No sound of its own — no sound track, or one referenced but
                // not in this package (a Version File's): not a failure. The transport is a
                // silent one of the composition's exact length, under the
                // same gate and the same end of the wait as a sound.
                guard !Task.isCancelled else { return }
                let frames = composition.reels.reduce(0) { $0 + max(0, $1.durationEditUnits) }
                await MainActor.run {
                    guard let self else { return }
                    self.playingPackageChannels = nil
                    self.decodedSourceChannels = nil
                    self.loadSilentTransport(frames: frames,
                                             editRateNum: composition.editRateNum,
                                             editRateDen: composition.editRateDen,
                                             reason: SilentTransportReason(outcome),
                                             gate: clockGate,
                                             then: soundIsIn)
                }
            } catch {
                // No sound to wait for: the picture follows whatever the
                // transport holds — possibly the previous composition's media —
                // as it did when the picture came second.
                clockGate.follow()
                await MainActor.run {
                    self?.soundWaitEnded(for: clockGate)
                    // Not "no sound": a sound that could not be read.
                    if self?.pictureClockGate === clockGate { self?.silentTransport = nil }
                    self?.warnUntilDismissed(String(localized: "Couldn't extract this DCP's audio (\(error.localizedDescription))."))
                }
            }

            await pictureAttached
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
        let gate = pictureClockGate
        // An extractor of its own, set up as the load's: a restart or a stop
        // cancels this one and never a load's.
        let own = DCPMediaExtractor()
        own.contentKeys = extractor.contentKeys
        own.ffmpegOverride = extractor.ffmpegOverride
        own.asdcpUnwrapOverride = extractor.asdcpUnwrapOverride
        let reRead = SoundReRead(gate: gate, extractor: own)
        soundReRead = reRead
        let channelCount = channels
        show(String(localized: "Reading the sound again with \(channelCount) channels for the new routing…"), duration: 6)
        Task { [weak self] in
            do {
                let wav = try await Self.discreteAudio(of: composition, channels: channels, extractor: own)
                await MainActor.run {
                    // Ended by a restart or a stop: the flag is the new load's.
                    guard let self, self.soundReRead === reRead else { return }
                    self.soundReRead = nil
                    self.isReloadingAudio = false
                    // A restart or a stop since: this sound is not the load's any more.
                    if self.playingCompositionID == compositionID, self.pictureClockGate === gate {
                        let position = self.playbackEngine.currentTime
                        let wasPlaying = self.playbackEngine.direction != .paused
                        self.decodedSourceChannels = channels
                        self.loadReferenceMedia(from: wav, seekingTo: position, resume: wasPlaying)
                    }
                }
            } catch {
                await MainActor.run {
                    guard let self else { return }
                    if self.soundReRead === reRead {
                        self.soundReRead = nil
                        self.isReloadingAudio = false
                    }
                    // The failure of a load that is over says nothing.
                    guard self.pictureClockGate === gate else { return }
                    self.warnUntilDismissed(String(localized: "Couldn't extract this DCP's audio (\(error.localizedDescription))."))
                }
            }
        }
    }

    /// Ends the re-read of a load that is over: its own extractor is
    /// cancelled, and Read All Channels is free at once.
    func endSoundReRead() {
        soundReRead?.extractor.cancel()
        soundReRead = nil
        if isReloadingAudio { isReloadingAudio = false }
    }

    func stopDCPPlayback() {
        playbackTask?.cancel()
        playbackTask = nil
        playingCompositionID = nil
        emptiedByFollow = nil
        // Nothing is open: no composition to say "no sound" for (a project
        // replaced with a silent CPL open kept saying it).
        silentTransport = nil
        monitorSolo.follow(nil)
        endSoundReRead()
        tearDownPicture()
        isOpeningPicture = false
        pictureClockGate?.follow()
        if let gate = pictureClockGate { soundWaitEnded(for: gate) }
        // The load is over: its gate is its token, and a re-read still
        // running for it must find it gone.
        pictureClockGate = nil
    }

    /// The wait for `gate`'s sound is over — loaded, failed or cancelled. A
    /// wait that a newer "Play this CPL" has replaced is not this one's to end.
    func soundWaitEnded(for gate: PictureClockGate) {
        guard pictureClockGate === gate else { return }
        isSoundPending = false
        resumesWhenSoundIsIn = false
        if isWaitingForSound { isWaitingForSound = false }
        // The 30 s banner must not outlive the wait it announces.
        withdrawLinkedSoundBanner()
    }

    /// How long a linked sound may be pending, its preview check unanswered,
    /// before the wait is said anyway: a slow scratch disk must not leave the
    /// transport dead with nothing on screen.
    static let linkedSoundNoticeDelay: TimeInterval = 0.3

    /// The wait for a linked sound's preview, for `gate`'s composition.
    ///
    /// `needsWriting` runs off the main thread (#32). Its answer "yes", or
    /// the sound still pending after `delay` with no answer yet, raises
    /// `isWaitingForSound` and says so; "no" takes back the banner, not the
    /// flag: the sound may still be extracted, and `soundWaitEnded` is the one
    /// place the flag comes down.
    /// Anything that arrives for a gate no longer current, or once the sound
    /// is in, does nothing.
    func watchLinkedSound(for gate: PictureClockGate,
                          delay: TimeInterval = AlphaDCPModel.linkedSoundNoticeDelay,
                          needsWriting: @escaping @Sendable () -> Bool) {
        let watch = LinkedSoundWatch(gate: gate)
        Task { [weak self] in
            let needed = await Task.detached(priority: .userInitiated) { needsWriting() }.value
            self?.linkedSoundAnswered(needed, watch: watch)
        }
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            self?.linkedSoundStillPending(watch: watch)
        }
    }

    private static var linkedSoundText: String {
        String(localized: "Preparing the linked sound for playback — the first time takes a while for a feature.")
    }

    private func linkedSoundAnswered(_ needed: Bool, watch: LinkedSoundWatch) {
        guard pictureClockGate === watch.gate, isSoundPending else { return }
        watch.answer = needed
        if needed {
            if !watch.raised { raiseLinkedSoundWait(watch: watch) }
        } else if watch.raised {
            withdrawLinkedSoundBanner()
        }
    }

    /// The linked-sound banner, if it is what the window shows, gives way to
    /// the message it was shown over — one still held, so not one the
    /// operator dismissed meanwhile — or to nothing.
    private func withdrawLinkedSoundBanner() {
        guard message == Self.linkedSoundText else { return }
        if let held = heldMessage {
            post(held.text, kind: held.kind, untilDismissed: true)
        } else {
            dismissMessage()
        }
    }

    private func linkedSoundStillPending(watch: LinkedSoundWatch) {
        guard pictureClockGate === watch.gate, isSoundPending,
              watch.answer == nil, !watch.raised else { return }
        raiseLinkedSoundWait(watch: watch)
    }

    private func raiseLinkedSoundWait(watch: LinkedSoundWatch) {
        watch.raised = true
        if !isWaitingForSound { isWaitingForSound = true }
        // Never in place of a warning already on screen ("reel 2 has no
        // picture"): the viewer's own notice says the sound is awaited.
        guard !(message != nil && messageKind == .warning) else { return }
        show(Self.linkedSoundText, duration: 30)
    }

    /// The viewer says the sound is being read whenever there is a real wait
    /// for it — over the picture, or where it says there is none — in a place
    /// of its own, never in place of a message about the picture.
    var showsSoundReadingNotice: Bool { isWaitingForSound }

    // MARK: Transport, as the operator drives it

    /// Play / pause, from the buttons and the keys. Refused while the sound
    /// of the composition on screen is not in the transport yet; a pause is
    /// always allowed.
    /// While the sound is pending, Play does nothing — except during a
    /// reload that will resume, where it is the operator's pause: the reload
    /// then stays paused.
    func togglePlayPause() {
        if isSoundPending {
            if resumesWhenSoundIsIn { resumesWhenSoundIsIn = false }
            if playbackEngine.direction != .paused { playbackEngine.pause() }
            return
        }
        // Nothing in the transport (an emptied player): Play has nothing to
        // play, and must not show playing over it.
        guard playbackEngine.direction != .paused || hasMountedMedia else { return }
        playbackEngine.togglePlayPause()
    }

    /// Whether the transport holds any media at all.
    var hasMountedMedia: Bool { playbackEngine.playerView?.currentItem != nil }

    /// Pause, from the timeline's own key. Also cancels a pending resume.
    func pause() {
        resumesWhenSoundIsIn = false
        playbackEngine.pause()
    }

    func shuttleForward() {
        guard !isSoundPending, hasMountedMedia else { return }
        playbackEngine.shuttleForward()
    }

    func shuttleReverse() {
        guard !isSoundPending else { return }
        playbackEngine.shuttleReverse()
    }

    /// Steps and seeks from the operator: refused while the sound is pending.
    /// They would move media that is being replaced, under a picture that
    /// does not follow it; the load then puts the playhead back. Refused, not
    /// kept: nothing pressed during the wait is replayed after it.
    func stepForward() {
        guard !isSoundPending else { return }
        playbackEngine.stepForward()
    }

    func stepBackward() {
        guard !isSoundPending else { return }
        playbackEngine.stepBackward()
    }

    func seek(to seconds: Double) {
        guard !isSoundPending else { return }
        playbackEngine.seek(to: seconds)
    }

    /// The scrub bar's drag, through the same refusal.
    func beginScrubbing() {
        guard !isSoundPending else { return }
        playbackEngine.beginScrubbing()
    }

    func scrub(to seconds: Double) {
        guard !isSoundPending else { return }
        playbackEngine.scrub(to: seconds)
    }

    func endScrubbing() { playbackEngine.endScrubbing() }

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
    ///
    /// `then` runs once the media is in the transport and the seek issued.
    func loadReferenceMedia(from url: URL, seekingTo seconds: Double? = nil, resume: Bool = false,
                            then loaded: (@MainActor (_ mounted: Bool) -> Void)? = nil) {
        referenceMediaURL = url
        let target = seconds ?? pendingSeek
        pendingSeek = nil
        // Numbered now, at the call: an unload or another load asked after
        // this point supersedes it, even before its Task has started.
        let request = playbackEngine.reserveLoad()
        Task {
            // Superseded — another load, or the player emptied meanwhile — the
            // media is not this one's: no seek, no resume. `loaded` still
            // runs: it is how a load's wait for its sound ends
            // (`soundWaitEnded`, under the load's own gate check), and a
            // re-read that replaced this load under the same gate must not
            // leave that wait up.
            let current = referenceMediaURL == url
            let mounted = current ? await playbackEngine.load(url: url, reserved: request) : false
            guard mounted else {
                loaded?(false)
                return
            }
            // A sound is in: the transport is no longer a silent one.
            silentTransport = nil
            applyAudioOutputDevice()
            applyAudioRouting()
            // After the load, never before: `load` resets the transport, so a
            // seek issued while the previous CPL was still mounted lands on
            // media that is about to be replaced.
            if let target { playbackEngine.seek(to: target) }
            if resume { playbackEngine.resume() }
            loaded?(true)
            // The card is still holding sound from the media just replaced, and
            // in continuous mode it will play it out under the new picture.
            deckLink.reprime()
        }
    }

    /// Point the transport at a silent one `frames` edit units long, for a
    /// composition with no sound of its own (`SilentTransport`): Play, the
    /// shuttle, steps, seeks and the end behave as with a sound, and nothing
    /// is heard. No routed output, the meters at rest, nothing to solo; the
    /// card is reprimed as after any change of media, so it plays out
    /// silence and not the sound it held.
    ///
    /// `then` runs as `loadReferenceMedia`'s does — once, mounted or not.
    /// What the transport holds (`referenceMediaURL`, `silentTransport`)
    /// changes only once the silent one is in: superseded, it never was.
    /// `gate`: the load it is for. If the silent transport cannot be built,
    /// that load, still current, empties the player rather than leave the
    /// previous CPL's sound in the transport under this picture.
    func loadSilentTransport(frames: Int, editRateNum: Int, editRateDen: Int,
                             reason: SilentTransportReason,
                             gate: PictureClockGate? = nil,
                             then loaded: (@MainActor (_ mounted: Bool) -> Void)? = nil) {
        let target = pendingSeek
        pendingSeek = nil
        // Numbered now, at the call, as a sound's load is.
        let request = playbackEngine.reserveLoad()
        let directory = silentTransportDirectory
        Task {
            let asset: AVAsset
            do {
                asset = try await SilentTransport.asset(frames: frames, editRateNum: editRateNum,
                                                        editRateDen: editRateDen, directory: directory)
            } catch {
                // Not expected (a temporary directory full or not writable):
                // said, the player emptied — Play then has nothing to run,
                // never the previous CPL's sound — and the wait ends.
                warnUntilDismissed(String(localized: "Couldn't extract this DCP's audio (\(error.localizedDescription))."))
                if let gate, pictureClockGate === gate { emptyPlayer(remembering: nil) }
                loaded?(false)
                return
            }
            guard await playbackEngine.load(asset: asset, reserved: request) else {
                loaded?(false)
                return
            }
            referenceMediaURL = nil
            silentTransport = reason
            applyAudioOutputDevice()
            applyAudioRouting()
            if let target { playbackEngine.seek(to: target) }
            loaded?(true)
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

/// What a composition plays, reel by reel: the picture and sound files (or
/// linked sources), where each starts, its key, and the reel's length. Two
/// CPLs that compare equal play the same thing; their subtitles, markers and
/// metadata may differ, and those follow the selection without a load.
struct PlaybackMedia: Equatable {
    struct Essence: Equatable {
        let filePath: String?
        let source: UUID?
        let entryPoint: Int
        let keyID: UUID?
        init?(_ ref: DCPAssetRef?) {
            // An essence slot with no file and no source plays nothing.
            guard let ref, !(ref.filePath ?? "").isEmpty || ref.sourceTrackID != nil else { return nil }
            filePath = ref.filePath
            source = ref.sourceTrackID
            entryPoint = ref.entryPoint
            keyID = ref.keyID
        }
    }
    struct Reel: Equatable {
        let picture: Essence?
        let sound: Essence?
        let duration: Int
    }
    let editRate: Double
    let reels: [Reel]

    /// Nothing to show or hear in any reel.
    var isEmpty: Bool { reels.allSatisfy { $0.picture == nil && $0.sound == nil } }
    /// Some reel has sound of its own.
    var hasSound: Bool { reels.contains { $0.sound != nil } }
    /// Where a playhead carried over from elsewhere lands in this media: on
    /// the last frame if it is there or past it (`atEnd`, nothing to play on
    /// into), else where it is.
    func playhead(for seconds: Double) -> (seconds: Double, atEnd: Bool) {
        guard let last = lastFrameTime, seconds.isFinite else { return (max(0, seconds.isFinite ? seconds : 0), false) }
        return seconds >= last - 0.001 ? (last, true) : (max(0, seconds), false)
    }

    /// Where the last frame starts, in seconds; nil without a length.
    var lastFrameTime: Double? {
        let frames = reels.reduce(0) { $0 + $1.duration }
        guard frames > 0, editRate > 0 else { return nil }
        return Double(frames - 1) / editRate
    }

    init(_ composition: DCPComposition) {
        editRate = composition.editRate
        reels = composition.reels.map {
            Reel(picture: Essence($0.picture), sound: Essence($0.sound), duration: $0.durationEditUnits)
        }
    }
}

/// Why the transport is a silent one: the composition has no sound track,
/// or its sound track is referenced but not in this package (as a Version
/// File's is: in its Original Version — but a damaged asset map reads the
/// same, so no more than that is said).
enum SilentTransportReason: Equatable {
    case noSoundTrack
    case soundNotInThisPackage

    init(_ outcome: DCPMediaExtractor.ExtractError) {
        if case .soundNotInThisPackage = outcome { self = .soundNotInThisPackage } else { self = .noSoundTrack }
    }

    /// The extractor's own rule, for a CPL that shares the mounted media:
    /// a sound slot with no file is "not in this package".
    init(of composition: DCPComposition) {
        self = composition.reels.contains { $0.sound != nil } ? .soundNotInThisPackage : .noSoundTrack
    }
}

/// The re-read running for a load: the load's gate and the re-read's own
/// extractor. Compared by identity: a re-read clears the flag only if it is
/// still the one running. Main-actor, like the model that holds it.
@MainActor
final class SoundReRead {
    let gate: PictureClockGate?
    let extractor: DCPMediaExtractor
    init(gate: PictureClockGate?, extractor: DCPMediaExtractor) {
        self.gate = gate
        self.extractor = extractor
    }
}

/// One "Play this CPL"'s wait for a linked sound's preview check.
@MainActor
private final class LinkedSoundWatch {
    let gate: PictureClockGate
    var answer: Bool?
    var raised = false
    init(gate: PictureClockGate) { self.gate = gate }
}
