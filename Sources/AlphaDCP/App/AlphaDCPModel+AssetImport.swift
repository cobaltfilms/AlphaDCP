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

// MARK: - AlphaDCPModel: importing assets
//
// Split out of AlphaDCPApp.swift, which had grown into a second god object.
// Holds everything that brings material into a project from disk: subtitle
// files (including subtitle MXFs, which are both a deliverable asset and a set
// of editable cues) and the picture/sound assets that populate the pool.

extension AlphaDCPModel {

    /// Bring subtitle files into the project as sources.
    ///
    /// Anything `FormatRegistry` can import is accepted — SRT, TTML, WebVTT,
    /// the DCP subtitle XMLs, and so on — because a lab is as likely to hand
    /// you an SRT as a conformed timed-text asset.
    func importSubtitleFiles() {
        guard store != nil else { return }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.prompt = String(localized: "Import")
        panel.message = String(localized: "Choose subtitle files to add to this project.")
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        importSubtitles(at: panel.urls)
    }

    func importSubtitles(at urls: [URL]) {
        guard let store else { return }
        var added = 0
        var pooled = 0
        var failures: [String] = []
        /// Sources that came from a format with no DCP look of its own.
        var unstyled: [UUID] = []
        /// Every source this call added, for the time-range check.
        var addedIDs: [UUID] = []

        for url in urls {
            // A subtitle MXF is a wrapper, and no format importer claims the
            // extension — so this used to answer a perfectly good delivered
            // asset with "unrecognised subtitle format". It is also genuinely
            // two things at once: a deliverable you can reference on a reel,
            // and a set of cues you can edit. It becomes both.
            if url.pathExtension.lowercased() == "mxf" {
                importSubtitleMXF(url, store: store,
                                  added: &added, pooled: &pooled, failures: &failures)
                continue
            }
            do {
                let data = try Data(contentsOf: url)
                // Extension AND bytes. Extension alone sent every .xml to the
                // TTML importer — including DCP ST 428-7 subtitle XML, which
                // came back named "TTML Import" with no language.
                let importer = FormatRegistry.shared.importer(
                    forFileExtension: url.pathExtension, data: data)
                guard let importer else {
                    failures.append(String(localized: "\(url.lastPathComponent): unrecognised subtitle format"))
                    continue
                }

                let tracks = try importer.import(data, options: nil)
                guard !tracks.isEmpty else {
                    failures.append(String(localized: "\(url.lastPathComponent): no subtitles found"))
                    continue
                }

                for (index, imported) in tracks.enumerated() {
                    // A fresh id per source: two imports of one file are two
                    // independent sources, and reusing the id would make the
                    // second silently replace the first in the reel graph.
                    // `Track.id` is a `let`, so rebuild rather than mutate.
                    let id = UUID()
                    // NAME FROM THE FILE, not from the format's internal title.
                    // A DCP subtitle XML has no track name to give — the
                    // importer falls back to the constant "DCP SMPTE Import",
                    // so three imported reels all showed the same meaningless
                    // row. The file name is what the user recognises; the
                    // format goes in the detail line instead.
                    let base = url.deletingPathExtension().lastPathComponent
                    let name = tracks.count > 1 ? "\(base) (\(index + 1))" : base
                    let track = Track(id: id,
                                      name: name,
                                      language: imported.language,
                                      subtitles: imported.subtitles,
                                      formatOrigin: imported.formatOrigin,
                                      timecodeOffset: imported.timecodeOffset,
                                      metadata: imported.metadata,
                                      frameRate: imported.frameRate)
                    let source = DCPSubtitleSource(
                        id: id,
                        name: track.name,
                        language: track.language.rawValue,
                        origin: .embedded(entry: DCPProjectArchive.embeddedEntry(for: id)),
                        style: DCPSubtitleStyle.extract(from: track),
                        cachedCueCount: track.subtitles.count,
                        sourceFormat: track.formatOrigin,
                        sourceAssetPath: url.path)
                    store.addSource(source, track: track)
                    added += 1
                    addedIDs.append(id)
                    if !Self.isDCPSubtitleFormat(track.formatOrigin) { unstyled.append(id) }
                }
            } catch {
                failures.append("\(url.lastPathComponent): \(error.localizedDescription)")
            }
        }

        if added > 0 || pooled > 0 { markDirty() }
        // An SRT, a WebVTT or an STL says WHEN and WHAT, and nothing about
        // font, size, colour or outline — and a DCP subtitle has to state all
        // of them. They get the delivery defaults at once, so the XML written
        // from them is the same whether or not anyone opens the sheet, and
        // then the sheet is offered so the look is a choice rather than an
        // accident found on a screen.
        offerTimebaseRebase(for: addedIDs)
        if !unstyled.isEmpty {
            // Counted at the film's rate when there is a film; with no
            // composition yet there is no rate to conform to, and the cues
            // are left as the file counted them.
            var defaults = DCPSubtitleExportSettings()
            let composition = selectedComposition ?? store.project.compositions.first
            if let composition { defaults.frameRate = FrameRate.closest(to: composition.editRate) }
            applySubtitleFormatting(defaults, to: unstyled, undoable: false,
                                    conformingFrameRate: composition != nil)
            formatSubtitles(unstyled, justImported: true)
        }
        exportWarnings = failures
        // Naming both outcomes: an MXF that landed in the assets but whose cues
        // could not be read (encrypted, no key) is a success and a limitation
        // at once, and "Imported 0" would report only the second half.
        var summary = String(localized: "Imported \(added) subtitle track(s).")
        if pooled > 0 {
            summary = String(localized: "Imported \(added) subtitle track(s); added \(pooled) MXF(s) to the assets.")
        }
        if !failures.isEmpty {
            summary += " " + String(localized: "\(failures.count) file(s) could not be read.")
        }
        post(summary, kind: failures.isEmpty ? .information : .warning,
             untilDismissed: !failures.isEmpty)
    }

    /// Brings a subtitle MXF in as BOTH an asset and, when it can be unwrapped,
    /// an editable track.
    ///
    /// The pool entry is the delivered file itself — what a reel references
    /// when the subtitles pass through untouched. The track is its cues, which
    /// is what you want the moment anything needs changing. Which one was
    /// wanted is not knowable from the file, and producing only one of them is
    /// how this looked broken.
    private func importSubtitleMXF(_ url: URL,
                                   store: DCPProjectStore,
                                   added: inout Int,
                                   pooled: inout Int,
                                   failures: inout [String]) {
        do {
            store.addPoolAsset(try DCPAssetImporter.importAsset(at: url))
            pooled += 1
        } catch {
            let reason = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            failures.append("\(url.lastPathComponent): \(reason)")
            return
        }
        importCues(fromSubtitleMXF: url, store: store, added: &added, failures: &failures)
    }

    /// The cues of a subtitle MXF already in the bin, as an editable track.
    func importCues(fromSubtitleMXF url: URL,
                    store: DCPProjectStore,
                    added: inout Int,
                    failures: inout [String]) {
        guard let xml = subtitleXML(fromMXF: url) else {
            // Encrypted without a key it still belongs in the pool — the asset
            // is usable, only its contents are not readable here.
            failures.append(String(localized: "\(url.lastPathComponent): the asset was added, but its cues could not be read (encrypted, or not a subtitle MXF)."))
            return
        }
        do {
            let tracks = try DCPPackageReader.subtitleTracks(fromXML: xml)
            guard let imported = tracks.first else {
                failures.append(String(localized: "\(url.lastPathComponent): no subtitles found"))
                return
            }
            let id = UUID()
            let track = Track(id: id,
                              name: url.deletingPathExtension().lastPathComponent,
                              language: imported.language,
                              subtitles: imported.subtitles,
                              formatOrigin: imported.formatOrigin,
                              timecodeOffset: imported.timecodeOffset,
                              metadata: imported.metadata,
                              frameRate: imported.frameRate)
            store.addSource(DCPSubtitleSource(
                id: id,
                name: track.name,
                language: track.language.rawValue,
                origin: .embedded(entry: DCPProjectArchive.embeddedEntry(for: id)),
                style: DCPSubtitleStyle.extract(from: track),
                cachedCueCount: track.subtitles.count,
                sourceFormat: track.formatOrigin,
                // The MXF stays on disk as a pool asset; remembering it here
                // is what lets the source row offer "Unwrap Essence" too.
                sourceAssetPath: url.path), track: track)
            added += 1
        } catch {
            failures.append("\(url.lastPathComponent): \(error.localizedDescription)")
        }
    }

    /// The ST 428-7 document inside a 429-5 wrapper, decrypting when a key for
    /// it is known.
    ///
    /// Keys come from the open package first, then the keystore. A standalone
    /// MXF carries no CPL, so there is no key ID to look up — trying is the
    /// only way to match, and it is cheap: a wrong key fails its check value
    /// or decrypts to something that is not XML.
    private func subtitleXML(fromMXF url: URL) -> Data? {
        if let plain = try? MXFKLVReader.extractSubtitleXML(from: url) { return plain }
        for key in contentKeys.values {
            if let xml = try? MXFKLVReader.extractSubtitleXML(from: url, contentKey: key) {
                return xml
            }
        }
        for bundle in DCPKeyBundle.allStored() {
            for entry in bundle.keys {
                guard let aes = bundle.aesKey(forKeyID: entry.keyID) else { continue }
                if let xml = try? MXFKLVReader.extractSubtitleXML(from: url, contentKey: aes) {
                    return xml
                }
            }
        }
        return nil
    }

    /// Bring media into the asset pool, for placing on reels.
    func importPoolAssets() {
        importFiles(AssetImportService.openAssetPanel())
    }

    /// Files dropped on the Assets, picked in Import Assets…, or brought in
    /// from the welcome screen — each sent where its kind belongs.
    ///
    /// A video container opens Create Picture from Video. A subtitle in a
    /// text format (SRT, WebVTT, STL…) becomes an editable subtitle source,
    /// with the formatting sheet offered: it used to be handed to the essence
    /// importer with everything else and come back "could not be read", from
    /// the one panel whose file filter invites it. Everything else — MXF, WAV,
    /// DCP subtitle XML — goes into the Assets as the file it is.
    func importFiles(_ dropped: [URL]) {
        importFiles(dropped, probing: DCPAssetImporter.importAssets(at:))
    }

    /// `probing` reads the essence files — the real importer, or a stand-in
    /// for a test that has no picture MXF to hand.
    func importFiles(_ dropped: [URL],
                     probing: ([URL]) -> (assets: [DCPPoolAsset], failures: [(URL, String)])) {
        guard let store, !dropped.isEmpty else { return }
        let videos = dropped.filter { AssetImportService.isVideoContainer($0) }
        // A DCP's own subtitle XML — CineCanvas or ST 428-7 — goes where
        // Import Subtitles… sends it, so it arrives as cues to place on a
        // reel. Taken as essence it became a bin row of "0 frames" that no
        // reel can hold, and an InterOp package brought in "with its assets"
        // came without its subtitles. A subtitle MXF is caught below, once
        // probed.
        let subtitles = dropped.filter {
            AssetImportService.isSubtitleTextFile($0) || AssetImportService.isDCPSubtitleXML($0)
        }
        let essence = dropped.filter {
            !AssetImportService.isVideoContainer($0) && !subtitles.contains($0)
        }

        var warnings: [String] = []
        var messages: [String] = []

        // The essence is read first, and the rate taken from its picture
        // (#34) BEFORE the subtitles of the same drop are imported: those are
        // conformed to the composition's rate as they arrive, and conforming
        // them at the sheet's 24 to then run the CPL at 25 would put every cue
        // on the wrong grid.
        let (imported, failures) = essence.isEmpty
            ? ([], []) : probing(essence)
        if !imported.isEmpty {
            markDirty()
            store.snapshotForUndo()
            if let adopted = adoptEditRate(ofFirstPictureIn: imported, snapshot: false) {
                messages.append(adopted)
            }
        }

        if !subtitles.isEmpty {
            importSubtitles(at: subtitles)
            warnings += exportWarnings
            if let said = message { messages.append(said) }
        }

        if !essence.isEmpty {
            for asset in imported { store.addPoolAsset(asset) }
            // A subtitle MXF is both, as Import Subtitles… makes it: the
            // delivered file in the bin, and its cues as a subtitle track.
            var cueFailures: [String] = []
            var cueTracks = 0
            for asset in imported where asset.kind == .subtitle
                && asset.path.lowercased().hasSuffix(".mxf") {
                importCues(fromSubtitleMXF: URL(fileURLWithPath: asset.path), store: store,
                           added: &cueTracks, failures: &cueFailures)
            }
            warnings += cueFailures
            if cueTracks > 0 {
                messages.append(String(localized: "Imported \(cueTracks) subtitle track(s)."))
            }
            // Batch-tolerant by design: per-file failures are collected and
            // reported through the model's warnings channel (the one the
            // findings strip reads), never a modal that aborts the batch.
            warnings += failures.map { "\($0.0.lastPathComponent): \($0.1)" }
            if failures.isEmpty {
                messages.append(imported.count == 1
                    ? String(localized: "Added 1 asset to the bin.")
                    : String(localized: "Added \(imported.count) assets to the bin."))
            } else {
                messages.append(failures.count == 1
                    ? String(localized: "Added \(imported.count); 1 file could not be read.")
                    : String(localized: "Added \(imported.count); \(failures.count) files could not be read."))
            }
        }

        // One per sheet; the rest are named in the warnings.
        warnings += videos.dropFirst().map {
            String(localized: "“\($0.lastPathComponent)” — Create Picture from Video takes one file at a time; choose it again once this one is queued.")
        }
        exportWarnings = warnings
        // Through show/warn, not set directly: a message set here had no timer
        // and stayed until clicked, under a warning sign, for "Added 1 asset
        // to the bin" (#17, #36). A file that could not be read is a warning.
        if !messages.isEmpty {
            let text = messages.joined(separator: " ")
            if warnings.isEmpty { show(text) } else { warnUntilDismissed(text) }
        }
        if let video = videos.first {
            createPictureFromVideo(source: video)
        }
    }

    /// Video and audio are asked for separately because they are different
    /// jobs: picking a picture MXF is a file choice, while sound is a routing
    /// decision across up to sixteen channels. One panel that accepts anything
    /// serves neither.
    func importVideoAssets() {
        let urls = AssetImportService.openVideoPanel()
        // The panel offers three kinds of file and only one of them is essence.
        // An MXF goes into the bin. A video container is what Create Picture
        // from Video is for, so it opens that sheet with the file already
        // chosen — the importer used to refuse it as "could not be read",
        // which blamed the file for the app's own division of labour. A loose
        // frame is neither: the encoder takes a video, not a sequence, so it
        // is named for what it is rather than failed silently.
        // An MXF master is a video, not essence: it goes with the containers.
        let (mxfs, rest) = urls.partitioned {
            $0.pathExtension.lowercased() == "mxf" && !AssetImportService.isVideoContainer($0)
        }
        let (videos, frames) = rest.partitioned { AssetImportService.isVideoContainer($0) }
        var warnings = frames.map { AssetImportService.pictureImportBlocker(for: $0) }
        if videos.count > 1 {
            // One transcode per sheet — a feature saturates the machine, and
            // the sheet's rate and colour choices are per file anyway.
            warnings += videos.dropFirst().map {
                String(localized: "“\($0.lastPathComponent)” — Create Picture from Video takes one file at a time; choose it again once this one is queued.")
            }
        }
        if !warnings.isEmpty {
            exportWarnings = warnings
            if videos.isEmpty {
                warn(warnings.count == 1
                     ? warnings[0]
                     : String(localized: "\(warnings.count) files are not DCP picture essence — see the warnings."),
                     duration: 8)
            }
        }
        importPoolAssets(from: mxfs, keepingWarnings: !warnings.isEmpty)
        if let video = videos.first {
            createPictureFromVideo(source: video)
        }
    }

    /// Sound goes through the MCA sheet rather than a bare file picker: the
    /// channel layout is the thing being chosen, not the file.
    func importAudioAssets() {
        beginAudioImport(prefilling: nil, placingOn: nil)
    }

    /// Import Audio, opened with a file or without one.
    ///
    /// A sound import is ONE asset: the routed channels are wrapped into a
    /// sound track file, the file goes into Assets, and the operator places it
    /// on the reels it belongs to. The routing used to be project state that
    /// the export wrote into every reel without sound — routing the opening's
    /// stems to reel 1 put them on the feature reel too.
    ///
    /// `url` pre-routes a file (a channel-named stem brings its whole set) for
    /// the channel order to be confirmed. `target` is the reel a WAV was
    /// dropped on; the finished asset is placed there and on nothing else.
    func beginAudioImport(prefilling url: URL?, placingOn target: ReelPlacementTarget?) {
        guard let store else { return }
        // The sheet writes through to the project as it is edited; Cancel puts
        // the routing back the way it was.
        audioImportRestorePoint = AudioRoutingRestorePoint(routing: store.project.audioRouting)
        pendingAudioSource = url
        pendingSoundTarget = target
        if let url {
            let current = store.project.audioRouting ?? DCPAudioRouting()
            let stems = DCPAudioRouting.stemSet(containing: url)
            if stems.count > 1 {
                audioRouting = current.adding(stems: stems, profile: store.project.profile).routing
            } else if let probe = DCPWAVProbe.probe(url) {
                audioRouting = current.adding(sourceAt: url.path,
                                              channelCount: probe.channelCount,
                                              profile: store.project.profile,
                                              bitDepth: probe.bitsPerSample,
                                              sampleRateHz: probe.sampleRateHz,
                                              durationSeconds: probe.durationSeconds)
            }
        }
        showingAudioImport = true
    }

    /// A WAV from the Bin, a sound slot or the timeline.
    func importSound(of asset: DCPPoolAsset, placingOn target: ReelPlacementTarget? = nil) {
        beginAudioImport(prefilling: URL(fileURLWithPath: asset.path), placingOn: target)
    }

    /// Import Audio's Import: the routed channels become ONE sound source in
    /// the project — linked, not converted. It is written as a sound track
    /// file for each reel it is on when the DCP is exported
    /// (DCPSourceMaterializer). Placed on the reel a WAV was dropped on, if
    /// one was, and nowhere else.
    func importRoutedSound(_ routing: DCPAudioRouting) {
        guard let store else { return }
        if let editing = editingSoundSourceID {
            saveEditedSoundSource(editing, routing: routing)
            return
        }
        guard let source = DCPSoundSource(routing: routing) else {
            warn(String(localized: "The routing has no source files, or their length is unknown — nothing to wrap."))
            return
        }
        let target = pendingSoundTarget
        store.snapshotForUndo()
        let id = store.addSoundSource(source)
        let placed = target.map {
            store.placeSoundSource(id, onReel: $0.reelIndex, of: $0.compositionID)
        } ?? false
        // The layout stays project state — it is what the CPL's
        // MainSoundConfiguration states. The files live in the source now.
        var layout = routing
        layout.assignments = [:]
        store.setAudioRouting(layout)
        finishAudioImport()
        markDirty()
        if placed, let target {
            syncPlaybackTimebase(boundaries: document?.dcpReelBoundaries ?? [])
            // Placed on a reel: the player takes what the CPL plays now.
            reloadCompositionPlaybackIfPlaying(target.compositionID)
        }
        let reel = "\((target?.reelIndex ?? 0) + 1)"
        show(placed
             ? String(localized: "“\(source.name)” is in Assets and on reel \(reel).")
             : String(localized: "“\(source.name)” is in Assets — place it on the reels it belongs to."),
             duration: 8)
    }

    // MARK: Editing a sound source

    /// Reopen Import Audio on a sound source that is already in the project.
    ///
    /// A source could be made and removed, and nothing in between: a centre
    /// channel routed to the wrong slot, or one stem replaced by a new mix,
    /// meant removing the source, importing it again and placing it back on
    /// every reel. The sheet opens on the source's own routing and saving
    /// keeps its id, so the reels it is on never notice.
    func editSoundSource(_ id: UUID) {
        guard let store, let source = store.soundSource(id) else { return }
        // The sheet edits the project's routing in place; Cancel restores it.
        audioImportRestorePoint = AudioRoutingRestorePoint(routing: store.project.audioRouting)
        pendingAudioSource = nil
        pendingSoundTarget = nil
        editingSoundSourceID = id
        store.setAudioRouting(source.routing)
        showingAudioImport = true
    }

    private func saveEditedSoundSource(_ id: UUID, routing: DCPAudioRouting) {
        guard let store else { return }
        guard DCPSoundSource(routing: routing) != nil else {
            warn(String(localized: "The routing has no source files, or their length is unknown — nothing to wrap."))
            return
        }
        // The undo step holds the routing as it was BEFORE the sheet opened,
        // not the half-edited one the sheet has been writing through.
        let edited = routing
        if let restore = audioImportRestorePoint { store.setAudioRouting(restore.routing) }
        store.snapshotForUndo()
        store.updateSoundSource(id, routing: edited)
        var layout = edited
        layout.assignments = [:]
        store.setAudioRouting(layout)
        let name = store.soundSource(id)?.name ?? ""
        let isPlaced = store.project.compositions.contains { composition in
            composition.reels.contains { $0.soundSourceID == id }
        }
        finishAudioImport()
        markDirty()
        // What is heard has to be what was just routed.
        if isPlaced { syncPlaybackTimebase(boundaries: document?.dcpReelBoundaries ?? []) }
        // A replaced file can be shorter than the reels were cut for. Said
        // now, with the reels named, rather than as "source too short" at the
        // end of an export.
        let short = store.reelsOutrunning(soundSource: id)
        if let first = short.first {
            let reel = "\(first.reel)"
            exportWarnings = short.map {
                let number = "\($0.reel)"
                return String(localized: "“\(name)” is now shorter than reel \(number) of “\($0.composition)” needs — shorten that reel's sound or use a longer file before exporting.")
            }
            warn(String(localized: "“\(name)” updated, but it is now too short for reel \(reel) — see the warnings."), duration: 12)
        } else {
            show(String(localized: "“\(name)” updated. Every reel it is on uses the new routing."), duration: 8)
        }
    }

    /// Import Audio's Cancel. The sheet writes through to the project as it is
    /// edited, so Cancel has to put the routing back the way it was.
    func cancelAudioImport() {
        if let restore = audioImportRestorePoint, let store,
           store.project.audioRouting != restore.routing {
            store.setAudioRouting(restore.routing)
            markDirty()
        }
        finishAudioImport()
    }

    func finishAudioImport() {
        audioImportRestorePoint = nil
        pendingAudioSource = nil
        pendingSoundTarget = nil
        editingSoundSourceID = nil
        showingAudioImport = false
    }

    /// `keepingWarnings` leaves whatever the caller already put in
    /// `exportWarnings` (and on screen) in place — `importVideoAssets` has
    /// just explained the files it did not hand over.
    func importPoolAssets(from urls: [URL], keepingWarnings: Bool = false) {
        guard let store, !urls.isEmpty else { return }

        let (assets, failures) = DCPAssetImporter.importAssets(at: urls)
        let adopted = adoptEditRate(ofFirstPictureIn: assets, snapshot: true)
        for asset in assets { store.addPoolAsset(asset) }
        if !assets.isEmpty { markDirty() }
        let reasons = failures.map { "\($0.0.lastPathComponent): \($0.1)" }
        exportWarnings = keepingWarnings ? exportWarnings + reasons : reasons
        if keepingWarnings && failures.isEmpty {
            // The caller's warning about the files it kept back is on screen:
            // the edit-rate sentence joins it rather than replacing it.
            if let adopted { addToMessage(adopted) }
            return
        }
        let added = failures.isEmpty
             ? String(localized: "Added \(assets.count) asset(s).")
             : String(localized: "Added \(assets.count); \(failures.count) could not be imported — see the warnings.")
        post([adopted, added].compactMap { $0 }.joined(separator: " "),
             kind: failures.isEmpty ? .information : .warning,
             untilDismissed: !failures.isEmpty)
    }

    /// `text` after the message on screen, as one message of that message's
    /// kind — and held if it was held; on its own when nothing is shown.
    func addToMessage(_ text: String) {
        guard let current = message else { return show(text) }
        let held = heldMessage?.text == current
        post([current, text].joined(separator: " "), kind: messageKind, untilDismissed: held)
    }

    /// The project takes the edit rate of the first picture brought into it
    /// while it holds nothing else (#34) — see
    /// `DCPProjectStore.editRateToAdopt`. Asked before the assets are added
    /// to the bin. Returns the sentence that says so.
    ///
    /// Only the compositions change, inside an undo step: CPLs added later
    /// take the first one's rate, so there is no second copy of it (the
    /// model's `defaultEditRate`) for undo to leave behind.
    func adoptEditRate(ofFirstPictureIn assets: [DCPPoolAsset], snapshot: Bool) -> String? {
        guard let store,
              let picture = assets.first(where: { $0.kind == .picture }),
              DCPProjectStore.editRateToAdopt(in: store.project,
                                              pictureRateNum: picture.editRateNum,
                                              pictureRateDen: picture.editRateDen) != nil
        else { return nil }
        if snapshot { store.snapshotForUndo() }
        guard let rate = store.adoptEditRate(ofFirstPictureIn: assets) else { return nil }
        markDirty()
        return Self.editRateAdoptedMessage(rate: rate, pictureName: picture.name)
    }

    static func editRateAdoptedMessage(rate: (num: Int, den: Int), pictureName: String) -> String {
        let fps = rate.den == 1
            ? "\(rate.num)"
            : String(format: "%.3f", Double(rate.num) / Double(rate.den))
        return String(localized: "Edit rate set to \(fps) fps, the rate of “\(pictureName)”: the first picture of a project with nothing in it yet.")
    }
}

private extension Array {
    func partitioned(by belongsToFirst: (Element) -> Bool) -> ([Element], [Element]) {
        var first: [Element] = []
        var second: [Element] = []
        for element in self {
            if belongsToFirst(element) { first.append(element) } else { second.append(element) }
        }
        return (first, second)
    }
}

/// The one reel a dropped WAV's sound goes on.
struct ReelPlacementTarget: Equatable {
    let compositionID: UUID
    let reelIndex: Int
}

/// The routing before Import Audio opened — itself optional, because a project
/// may have had none.
struct AudioRoutingRestorePoint {
    let routing: DCPAudioRouting?
}

// MARK: - The look of a subtitle that arrived without one

/// Which sources the formatting sheet is open on.
struct SubtitleFormattingRequest: Identifiable, Equatable {
    let id = UUID()
    var sourceIDs: [UUID]
    /// True when the sheet opened by itself after an import, which changes
    /// only what it says at the top.
    var justImported: Bool
}

extension AlphaDCPModel {

    /// True for the two formats that already carry a DCP look — ST 428-7 and
    /// CineCanvas XML. Everything else (`srt`, `vtt`, `stl`, `ttml`…) is
    /// converted to one of them at export and has no font of its own.
    static func isDCPSubtitleFormat(_ formatOrigin: String?) -> Bool {
        guard let origin = formatOrigin?.lowercased() else { return false }
        return origin.hasPrefix("dcp")
    }

    /// Open the formatting sheet on these sources.
    func formatSubtitles(_ ids: [UUID], justImported: Bool = false) {
        guard let store else { return }
        let known = ids.filter { store.project.subtitleSource($0) != nil }
        guard !known.isEmpty else { return }
        subtitleFormattingRequest = SubtitleFormattingRequest(sourceIDs: known,
                                                              justImported: justImported)
    }

    /// What the sheet opens showing: the first source's own look, and where
    /// its cues sit by default.
    func subtitleFormattingSettings(for ids: [UUID]) -> DCPSubtitleExportSettings {
        guard let store, let id = ids.first, let track = store.track(for: id) else {
            return DCPSubtitleExportSettings()
        }
        var vPosition = 8.0
        if case .percentage(let stored) = track.defaultVerticalPosition {
            vPosition = DCPExportVPosition.displayed(fromStored: stored)
        }
        var settings = DCPSubtitleExportSettings(style: DCPSubtitleStyle.extract(from: track),
                                                 vPositionFromBottom: vPosition)
        if case .percentage(let stored) = track.defaultHorizontalPosition {
            settings.hPosition = stored
        }
        // The rate the film runs at, not the 25 fps an SRT is read with: the
        // sheet proposed "25 fps" in a 24 fps project.
        let composition = selectedComposition ?? store.project.compositions.first
        settings.frameRate = composition.map { FrameRate.closest(to: $0.editRate) }
            ?? track.effectiveFrameRate(default: .fps24)
        return settings
    }

    /// Write a look onto subtitle sources: font, size, weight, colour, outline
    /// and line height into each one's style, and the default position onto
    /// its track. These are the values the ST 428-7 / CineCanvas XML is
    /// written with at export.
    func applySubtitleFormatting(_ settings: DCPSubtitleExportSettings, to ids: [UUID],
                                 undoable: Bool = true, conformingFrameRate: Bool = true) {
        guard let store else { return }
        if undoable { store.snapshotForUndo() }
        for id in ids {
            guard var track = store.track(for: id) else { continue }
            settings.applying(to: DCPSubtitleStyle.extract(from: track)).apply(to: &track)
            track.defaultHorizontalPosition = .percentage(settings.hPosition)
            track.defaultVerticalPosition = .percentage(
                DCPExportVPosition.stored(fromDisplayed: settings.vPositionFromBottom))
            // The sheet's Frame Rate is the rate the cues are counted in. It
            // was shown and then ignored, so choosing the film's rate left the
            // export still refusing a "25 fps track". Wall-clock times are
            // kept: this changes how each time is counted, never when it is.
            if conformingFrameRate,
               track.effectiveFrameRate(default: .fps24) != settings.frameRate
                || track.subtitles.contains(where: { $0.startTime.frameRate != settings.frameRate }) {
                track.subtitles = track.subtitles.map { cue in
                    var moved = cue
                    moved.startTime = cue.startTime.converted(to: settings.frameRate)
                    moved.endTime = cue.endTime.converted(to: settings.frameRate)
                    return moved
                }
                track.frameRate = settings.frameRate
            }
            store.updateTrack(track)
        }
        markDirty()
        refreshDeckLinkSubtitles()
    }
}

// MARK: - Subtitles timed against 01:00:00:00

extension AlphaDCPModel {

    /// The hour offset of a subtitle source's cues, when they sit outside the
    /// film — see `SubtitleHourOffset`.
    func subtitleHourOffset(for id: UUID) -> SubtitleHourOffset.Finding? {
        guard let store, let source = store.project.subtitleSource(id),
              let track = store.track(for: id) else { return nil }
        return SubtitleHourOffset.detect(source: source, track: track, in: store.project)
    }

    /// Take the whole hours off a source's cues, in place, as one undo step.
    func rebaseSubtitleTimebase(_ id: UUID) {
        guard let store, let track = store.track(for: id),
              let finding = subtitleHourOffset(for: id) else { return }
        store.snapshotForUndo()
        store.updateTrack(SubtitleHourOffset.rebased(track, removingHours: finding.hours))
        markDirty()
        refreshDeckLinkSubtitles()
        let name = store.project.subtitleSource(id)?.name ?? track.name
        show(String(localized: "“\(name)” rebased from \(finding.baseLabel) to 00:00:00:00."), duration: 8)
    }

    /// Right after an import: say that a subtitle is timed against another
    /// hour, and offer the correction while the reason is still obvious.
    func offerTimebaseRebase(for ids: [UUID]) {
        guard let store else { return }
        let found = ids.compactMap { id -> (UUID, String, SubtitleHourOffset.Finding)? in
            guard let finding = subtitleHourOffset(for: id),
                  let name = store.project.subtitleSource(id)?.name else { return nil }
            return (id, name, finding)
        }
        guard let first = found.first else { return }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = found.count == 1
            ? String(localized: "“\(first.1)” is outside the film's time range")
            : String(localized: "\(found.count) subtitles are outside the film's time range")
        let start = first.2.firstCue.smpteString
        alert.informativeText = String(localized: "The first subtitle is at \(start): the file is timed against \(first.2.baseLabel), and a DCP composition starts at 00:00:00:00. Left as it is, the subtitles appear late or not at all.\n\nRebasing takes the whole hours off every subtitle and changes nothing else. It can be undone, and it stays available from the subtitle's menu in the Assets.")
        alert.addButton(withTitle: String(localized: "Rebase to 00:00:00:00"))
        alert.addButton(withTitle: String(localized: "Keep As It Is"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        for (id, _, _) in found { rebaseSubtitleTimebase(id) }
        if found.count > 1 {
            show(String(localized: "\(found.count) subtitles rebased to 00:00:00:00."), duration: 8)
        }
    }
}
