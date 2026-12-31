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

// Everything AlphaDCP does on the way IN: importing a DCP package, resolving a
// Version File against its Original Version, unlocking an encrypted package with
// a key file or KDM, mapping a reader result onto the project model, opening our
// own `.alphadcp` documents, and migrating a legacy AlphaSUB project.
//
// Split out of AlphaDCPApp.swift, where `AlphaDCPModel` is declared. Behaviour
// is unchanged — these are the same members, moved.

extension AlphaDCPModel {

    // MARK: Importing a DCP

    /// Pick a DCP folder to import.
    func importDCPPackage() {
        guard confirmReplacingProject() else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "Import")
        panel.message = String(localized: "Choose a DCP folder (the one containing ASSETMAP).")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        importDCP(at: url)
    }

    /// Read a DCP and turn it into a project.
    ///
    /// The reel/asset graph is reused verbatim — `DCPPackageReader` already
    /// produces `DCPComposition`, which is exactly what `DCPProject` stores, so
    /// nothing is re-modelled on the way in. Each subtitle track the reader
    /// recovered becomes an `.embedded` source, seeded with the track's own id
    /// so any `sourceTrackID` already pointing at it keeps resolving.
    ///
    /// Content keys are deliberately NOT carried into the project:
    /// `DCPPackageReader.ImportResult` keeps them out of `DCPComposition` for
    /// the same reason, and `DCPProject` is a Codable document that gets written
    /// to disk. An AES key must not end up in a saved project file.
    /// Returns true when the package imported — the caller persists keys to
    /// the keystore only then, so a mismatched key file is never stored.
    @discardableResult
    func importDCP(at url: URL, keyBundle: DCPKeyBundle? = nil, keySourceName: String? = nil) -> Bool {
        do {
            var result = try DCPPackageReader.read(packageURL: url, keyBundle: keyBundle)
            let link = linkOriginalVersionIfNeeded(&result, packageURL: url)
            applyImported(result, from: url)
            reportVersionFileLink(link, packageURL: url)
            reportImportConformance(packageURL: url)
            return true
        } catch DCPPackageReader.ReadError.encrypted {
            // Keys were supplied but didn't cover this package. Say WHAT they
            // were for (a KDM names its content) instead of a bare failure,
            // then let the user point at another file.
            if let keySourceName {
                warn(String(localized: "The KDM for “\(keySourceName)” doesn't unlock \(url.lastPathComponent) — its KeyIds don't match this DCP."),
                     duration: 10)
            } else if keyBundle != nil {
                warn(String(localized: "That key file doesn't contain the keys for this DCP — its KeyIds don't match."),
                     duration: 8)
            } else if let fromLibrary = Self.libraryKeyBundle(for: url) {
                // The facility's folder of key files, before asking anyone.
                if importDCP(at: url, keyBundle: fromLibrary) {
                    DCPContentKeys.keep(fromLibrary, opening: QCKeys.requiredKeyIDs(packageURL: url))
                    return true
                }
                return false
            }
            promptForDCPKeys(packageURL: url)
        } catch {
            warnUntilDismissed(error.localizedDescription)
        }
        return false
    }

    /// The keys of the package at `url` that the folder of key files holds,
    /// as one bundle, or nil when it holds none of them.
    static func libraryKeyBundle(for url: URL) -> DCPKeyBundle? {
        let needed = QCKeys.requiredKeyIDs(packageURL: url)
        let found = DCPDigestLibrary.bundles(covering: needed)
        guard !found.isEmpty else { return nil }
        let keys = found.flatMap(\.bundle.keys).filter { key in
            UUID(uuidString: DCPDigestLibrary.IndexCache.bare(key.keyID)).map(needed.contains) ?? false
        }
        guard !keys.isEmpty else { return nil }
        let first = found[0].bundle
        return DCPKeyBundle(packageName: first.packageName, contentTitle: first.contentTitle,
                            createdISO8601: first.createdISO8601, keys: keys, isInterop: first.isInterop)
    }

    // MARK: Version Files

    /// Finds the OV a Version File depends on, without asking.
    ///
    /// A VF ships only what it changes and references the rest by UUID. Opened
    /// on its own it used to report "Reel 1 has no picture file assigned.
    /// Assign a picture MXF from Assets." — telling the operator to hand-repair
    /// a package that is not broken, while the OV sat in the next folder along.
    private func linkOriginalVersionIfNeeded(
        _ result: inout DCPPackageReader.ImportResult,
        packageURL: URL
    ) -> DCPVersionFileLinker.AutoLinkResult? {
        var compositions = result.compositions.isEmpty ? [result.composition] : result.compositions
        guard DCPVersionFileLinker.isVersionFile(compositions) else { return nil }

        let link = DCPVersionFileLinker.autoLink(&compositions, packageRoot: packageURL)
        result.compositions = compositions
        // `composition` is the singular accessor the player and panels read;
        // leaving it pointing at the pre-link copy would resolve the reels
        // everywhere except where the picture is actually opened.
        if let first = compositions.first { result.composition = first }
        return link
    }

    /// Says what happened, and offers the file picker when the search failed.
    ///
    /// Silence on success is deliberate: an operator who keeps the OV beside
    /// the VF, which is the normal case, should simply see the picture appear.
    private func reportVersionFileLink(_ link: DCPVersionFileLinker.AutoLinkResult?,
                                       packageURL: URL) {
        guard let link else { return }
        if link.isComplete, let ov = link.originalVersion {
            show(String(localized: "Version File — picture and sound loaded from \(ov.lastPathComponent)."),
                 duration: 6)
            return
        }
        promptForOriginalVersion(packageURL: packageURL, missingCount: link.stillMissing.count)
    }

    /// Native conformance pass on an imported package. Marker tracks and
    /// IssueDates are the defects labs reject that easyDCP's own validator
    /// passes (a delivered feature was the case in point), so an import
    /// is exactly where AlphaDCP should say something.
    ///
    /// What is wrong AND stored in the project model — a marker offset past
    /// the end of its reel — is corrected here, immediately. What is wrong
    /// but not stored — the marker track's IntrinsicDuration, the IssueDates
    /// — needs no correction: the writer derives the duration from the reel
    /// and writes UTC dates on the next export, which the notes say
    /// explicitly so the user knows the re-export will be clean.
    private func reportImportConformance(packageURL: URL) {
        // No hashing: this is a structural read of the XML plus the wrapped
        // subtitle documents, fast even on a multi-hundred-GB package.
        // The keys are already loaded at this point (`applyImported` assigns
        // them before this runs), so an encrypted package's subtitles can be
        // opened and their fonts checked rather than skipped.
        let contexts = PackageContextBuilder.build(
            at: packageURL, options: ValidationOptions(hashPolicy: .none,
                                                       contentKeys: Array(contentKeys.values),
                                                       // None of the watched rules reads the picture header.
                                                       inspectPictureDescriptor: false))
        guard let ctx = contexts.first(where: { $0.rootURL == packageURL })
                ?? contexts.first else { return }
        let watched: Set<String> = ["ST429-7-MARKER-IN-RANGE",
                                    "ST429-7-MARKER-TRACK-SPAN",
                                    "ST429-ISSUE-DATE-UTC",
                                    "ST428-7-FONT-COVERAGE",
                                    "ST428-7-FONT-PRESENT"]
        let watchedFindings = ValidationEngine.run(ctx).findings
            .filter { watched.contains($0.ruleID) }
        let found = Set(watchedFindings.map(\.ruleID))

        // The defects that live in the project model, corrected now because
        // inheriting them verbatim would re-export another tool's mistake
        // under our name: a marker pointing past the end of its reel (clamped
        // to the last frame — a slip, not a reason to discard the marker),
        // and a sound configuration naming channels that do not exist.
        let clamped = store?.clampMarkersToReels() ?? 0
        let soundRepair = store?.repairSoundConfiguration()

        var notes: [String] = []
        if found.contains("ST429-7-MARKER-TRACK-SPAN") {
            notes.append(String(localized: "The marker track's IntrinsicDuration is wrong in the imported package — a defect labs reject. AlphaDCP writes the correct value (the reel duration) on export."))
        }
        if found.contains("ST429-7-MARKER-IN-RANGE") {
            notes.append(String(localized: "A marker lies outside its own marker track in the imported package. The corrected marker track is written on export."))
        }
        // Quoted verbatim rather than summarised: the finding names the
        // characters and the first line that needs them, and a font defect is
        // one an operator has to fix at the source — there is no export-time
        // repair that invents a glyph.
        for finding in watchedFindings
        where finding.ruleID == "ST428-7-FONT-COVERAGE" || finding.ruleID == "ST428-7-FONT-PRESENT" {
            notes.append(finding.message)
        }
        if found.contains("ST429-ISSUE-DATE-UTC") {
            notes.append(String(localized: "IssueDates carry a numeric timezone offset in the imported package. AlphaDCP rewrites them in UTC on export."))
        }
        if clamped > 0 {
            notes.append(String(localized: "\(clamped) marker(s) pointed past the end of their reel and were clamped to the last frame."))
        }
        // Named rather than summarised: "the sound configuration was invalid"
        // sends an operator hunting through a string where two characters are
        // wrong, and leaves them unable to tell whether the mix is at risk.
        if let repair = soundRepair {
            if repair.isComplete {
                notes.append(String(localized: "The CPL described its channel layout as \(repair.original), which names channels no SMPTE symbol register defines — the signature of a DaVinci Resolve DCP export, through version 20. AlphaDCP corrected it to \(repair.corrected). The mix itself is untouched; the corrected layout is written on export."))
            } else {
                notes.append(String(localized: "The CPL describes its channel layout as \(repair.original), which names channels no SMPTE symbol register defines. AlphaDCP could not tell which channels were meant, so the layout was left exactly as imported — set it in the Metadata tab before exporting."))
            }
        }
        guard !notes.isEmpty else { return }
        migrationWarnings += notes
        warn(String(localized: "Import found \(notes.count) package defect(s) — corrected on export; details in the Metadata tab."),
             duration: 10)
    }

    /// Asks the operator to point at the OV, then links it.
    func promptForOriginalVersion(packageURL: URL, missingCount: Int) {
        let panel = NSOpenPanel()
        panel.message = String(localized: "This is a Version File: \(missingCount) of its assets live in the Original Version, which isn't beside it. Choose the OV package folder.")
        panel.prompt = String(localized: "Use as OV")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = packageURL.deletingLastPathComponent()
        panel.begin { [weak self] response in
            guard response == .OK, let ovURL = panel.url else { return }
            Task { @MainActor in self?.linkOriginalVersion(at: ovURL) }
        }
    }

    /// Links a hand-picked OV into the open project.
    func linkOriginalVersion(at ovURL: URL) {
        guard let store else { return }
        var compositions = store.project.compositions
        let totalMissingCount = DCPVersionFileLinker.missingAssets(in: compositions).count
        let resolvedCount = DCPVersionFileLinker.link(&compositions, using: ovURL)
        guard resolvedCount > 0 else {
            // Naming the folder matters: on a drive of near-identical package
            // names, "that one isn't it" is the whole message.
            warn(String(localized: "\(ovURL.lastPathComponent) doesn't contain any of the assets this Version File is missing — it isn't the matching OV."),
                 duration: 8)
            return
        }
        store.replaceCompositions(compositions)
        isDirty = true
        let remainingCount = DCPVersionFileLinker.missingAssets(in: compositions).count
        // Still missing assets is a package that cannot be exported.
        post(remainingCount == 0
             ? String(localized: "Linked \(resolvedCount) asset(s) from \(ovURL.lastPathComponent) — the Version File is complete.")
             : String(localized: "Linked \(resolvedCount) of \(totalMissingCount) asset(s) from \(ovURL.lastPathComponent); \(remainingCount) still missing."),
             kind: remainingCount == 0 ? .information : .warning, duration: 8)
    }

    /// Asks for the key file of an encrypted DCP (native `.keys.json`, an
    /// EasyDCP `.dcpdig` digest, or a KDM addressed to this installation),
    /// persists it to the keystore so later opens resolve silently, then
    /// retries the import with the loaded keys. Same flow as AlphaSub's
    /// unlock prompt, plus the KDM branch.
    func promptForDCPKeys(packageURL: URL) {
        let panel = NSOpenPanel()
        panel.message = String(localized: "This DCP is encrypted. Choose its key file — the .dcpdig written at export (.keys.json from earlier versions), an easyDCP .dcpdig digest, or a KDM (.xml/.kdm) addressed to this installation.")
        panel.prompt = String(localized: "Unlock")
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        var types: [UTType] = [.json, .xml]
        if let dcpdig = UTType(filenameExtension: "dcpdig") { types.append(dcpdig) }
        if let kdm = UTType(filenameExtension: "kdm") { types.append(kdm) }
        panel.allowedContentTypes = types
        panel.directoryURL = packageURL.deletingLastPathComponent()
        panel.begin { [weak self] response in
            guard response == .OK, let keyURL = panel.url else { return }
            self?.unlockDCP(packageURL: packageURL, withKeyFile: keyURL)
        }
    }

    /// Loads the picked key file — dispatching on content, not extension —
    /// and retries the import. A KDM additionally reports its content title,
    /// so a wrong-package retry can name what the KDM is actually for.
    private func unlockDCP(packageURL: URL, withKeyFile keyURL: URL) {
        do {
            let data = try Data(contentsOf: keyURL)
            if DCPKDMParser.looksLikeKDM(data) {
                let parsed = try DCPKDMParser.parse(url: keyURL, signer: DCPSigner.shared())
                if importDCP(at: packageURL, keyBundle: parsed.bundle,
                             keySourceName: parsed.contentTitle) {
                    try? parsed.bundle.saveToKeystore()
                }
            } else {
                let bundle = try DCPKeyBundle.loadAny(from: keyURL)
                if importDCP(at: packageURL, keyBundle: bundle) {
                    DCPContentKeys.keep(bundle, opening: QCKeys.requiredKeyIDs(packageURL: packageURL))
                }
            }
        } catch {
            warn(error.localizedDescription, duration: 10)
        }
    }

    /// File ▸ Import KDM… — store the content keys of a KDM addressed to this
    /// installation in the keystore. The matching DCP then imports (and any
    /// currently failing one retries) without prompting.
    func importKDM() {
        let panel = NSOpenPanel()
        panel.message = String(localized: "Choose a KDM (.xml or .kdm) addressed to this installation's signer certificate.")
        panel.prompt = String(localized: "Import")
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        var types: [UTType] = [.xml]
        if let kdm = UTType(filenameExtension: "kdm") { types.append(kdm) }
        panel.allowedContentTypes = types
        panel.begin { [weak self] response in
            guard response == .OK, let kdmURL = panel.url else { return }
            guard let self else { return }
            do {
                let parsed = try DCPKDMParser.parse(url: kdmURL, signer: DCPSigner.shared())
                try? parsed.bundle.saveToKeystore()
                // A KDM addressed to us is a DKDM by definition: keep it in
                // Key Management too, where it can be issued from — the bare
                // keys in the store would not remember the window it allows.
                _ = try? KeyLibraryStore.shared.addReceivedDKDM(at: kdmURL) { _ in
                    KeyLibraryStore.DKDMSummary(
                        contentTitle: parsed.contentTitle, cplID: parsed.cplID,
                        notBefore: parsed.notValidBefore, notAfter: parsed.notValidAfter,
                        keyCount: parsed.keyCount, recipientSubject: parsed.recipientSubjectName)
                }
                let from = DCPKDMParser.KDMError.dayFormatter.string(from: parsed.notValidBefore)
                let to = DCPKDMParser.KDMError.dayFormatter.string(from: parsed.notValidAfter)
                // String(keyCount), not keyCount: interpolating the Int would
                // make the runtime key "%lld" while the extractor emits "%@".
                self.show(String(localized: "\(String(parsed.keyCount)) content keys stored for “\(parsed.contentTitle)” (valid \(from) – \(to)). The matching DCP now opens without prompting."),
                          duration: 8)
            } catch {
                self.warn(error.localizedDescription, duration: 10)
            }
        }
    }

    /// Turn a reader result into the current project.
    /// How an imported track is timed.
    ///
    /// A MULTI-REEL package imports one track per reel, each counting from its
    /// own zero — ST 428-7 requires every reel's timed-text asset to start at
    /// 00:00:00:ZeroE — and `DCPPackageReader` stamps that fact into the
    /// track's metadata. Ignoring it and treating every imported track as
    /// composition time put reel 2's subtitles at the top of the film: they
    /// appeared, but in the wrong reel and out of sync.
    ///
    /// A single-reel or single-composition package is merged and already
    /// rebased to composition time by the reader, so it stays `.compositionTime`.
    /// Internal, not private: this is the rule that decides whether an
    /// imported subtitle plays in the right reel, and it is worth a test.
    func importedBinding(for track: Track,
                                 in compositions: [DCPComposition])
    -> DCPSubtitleSource.Binding {
        guard track.metadata[DCPPackageReader.reelLocalMetadataKey] == "1",
              let indexText = track.metadata[DCPPackageReader.reelIndexMetadataKey],
              let reelIndex = Int(indexText),
              let cplText = track.metadata[DCPPackageReader.reelCompositionMetadataKey],
              let cplID = UUID(uuidString: cplText),
              let composition = compositions.first(where: { $0.uuid == cplID }),
              composition.reels.indices.contains(reelIndex)
        else { return .compositionTime }

        return .reelLocal(compositionID: cplID, reelIndex: reelIndex)
    }

    /// Which CPL a parsed subtitle track came from.
    ///
    /// Matched by the reel asset the reader recorded on the track, falling back
    /// to the sole composition when a package has only one — which is the
    /// common case and the one where guessing is not a guess.
    /// Internal, not private: which CPL a track belongs to decides whether it
    /// draws at all, and that is worth testing against real packages.
    func compositionOwning(_ track: Track,
                                   in compositions: [DCPComposition]) -> UUID? {
        if compositions.count == 1 { return compositions[0].uuid }

        // What the reader actually recorded: the CPL it parsed the track out
        // of. This is the authoritative answer and needs no guessing, so it is
        // asked first.
        if let cplText = track.metadata[DCPPackageReader.reelCompositionMetadataKey],
           let cplID = UUID(uuidString: cplText),
           compositions.contains(where: { $0.uuid == cplID }) {
            return cplID
        }

        // Then the reel's subtitle asset id, for tracks that carry one — an
        // export round-trip stamps it. Matching on the id rather than on
        // ordering matters because a package whose CPLs are not all subtitled
        // would make position lie.
        if let assetID = track.metadata["dcp_resource_id"] {
            for composition in compositions {
                for reel in composition.reels
                where reel.subtitle?.uuid.uuidString.caseInsensitiveCompare(assetID) == .orderedSame {
                    return composition.uuid
                }
            }
        }
        // Last resort: the language the CPL declares — which many CPLs do not,
        // so this answers nil more often than it looks.
        return compositions.first { $0.language == track.language.rawValue }?.uuid
    }

    /// The file name of the subtitle asset a track came from, if the package
    /// names one. Matched by the reel's `sourceTrackID`, which the reader sets
    /// when it parses a reel's timed-text asset into a Track.
    private func subtitleFileName(for trackID: UUID,
                                  in result: DCPPackageReader.ImportResult) -> String? {
        let compositions = result.compositions.isEmpty ? [result.composition] : result.compositions
        for composition in compositions {
            for reel in composition.reels {
                guard let subtitle = reel.subtitle,
                      subtitle.sourceTrackID == trackID,
                      let path = subtitle.filePath else { continue }
                return (path as NSString).lastPathComponent
            }
        }
        return nil
    }

    /// The imported package's own `MainMarkers` tracks, as project marker sets.
    ///
    /// The reader has always parsed these into `DCPReel.markers`, and nothing
    /// ever carried them into `project.markers` — which is the only place the
    /// conformance rules look. The effect was a *false* Bv2.1 failure: a
    /// feature that carries FFOC, FFEC, FFMC and LFOC, exactly as RDD 52 §8.5
    /// requires, was told twice over that its markers were missing. A
    /// validator that invents violations is worse than one that finds none,
    /// because the operator learns to scroll past the strip.
    ///
    /// It also silently discarded them on the way out: a package imported and
    /// re-exported lost its marker track entirely.
    func importedMarkerSets(from compositions: [DCPComposition]) -> [DCPMarkerSet] {
        compositions.flatMap { composition in
            composition.reels.enumerated().compactMap { index, reel -> DCPMarkerSet? in
                guard let markers = reel.markers, !markers.isEmpty else { return nil }
                return DCPMarkerSet(compositionID: composition.uuid,
                                    reelIndex: index,
                                    markers: markers)
            }
        }
    }

    private func applyImported(_ result: DCPPackageReader.ImportResult, from url: URL) {
        let compositions = result.compositions.isEmpty ? [result.composition] : result.compositions

        var sources: [DCPSubtitleSource] = []
        var tracks: [UUID: Track] = [:]
        for track in result.tracks {
            // Prefer the subtitle asset's own file name. A package's subtitle
            // XMLs carry no track name, so every one of them arrives called
            // "DCP SMPTE Import" — three reels, three identical rows. The
            // file name distinguishes them; the format moves to the detail
            // line via `sourceFormat`.
            let assetName = subtitleFileName(for: track.id, in: result)
            let source = DCPSubtitleSource(
                id: track.id,
                name: assetName ?? track.name,
                language: track.language.rawValue,
                origin: .embedded(entry: DCPProjectArchive.embeddedEntry(for: track.id)),
                binding: importedBinding(for: track, in: compositions),
                style: DCPSubtitleStyle.extract(from: track),
                cachedCueCount: track.subtitles.count,
                sourceFormat: track.formatOrigin,
                compositionID: compositionOwning(track, in: compositions),
                // Which packaged asset these cues were read from, so the Bin
                // can still offer to unwrap it after the reel slot has been
                // re-pointed at the parsed track.
                sourceAssetPath: track.metadata[DCPPackageReader.sourceAssetMetadataKey])
            sources.append(source)
            tracks[track.id] = track
        }

        var project = DCPProject(
            title: url.deletingPathExtension().lastPathComponent,
            standard: compositions.first?.standard ?? .smpte,
            compositions: compositions,
            subtitleSources: sources,
            markers: importedMarkerSets(from: compositions))
        project.sourcePackagePath = url.path
        if let first = compositions.first {
            project.cplMetadata = Self.cplMetadata(importedFrom: first)
            // Each further CPL keeps what IT declared. Only the first one's
            // metadata used to be read, so a package of two CPLs opened with
            // the second described by the first — and an Update DCP then wrote
            // that description over the second CPL on disk.
            var others: [UUID: DCPCPLMetadata] = [:]
            for composition in compositions.dropFirst() {
                others[composition.uuid] = Self.cplMetadata(importedFrom: composition)
            }
            project.compositionMetadata = others.isEmpty ? nil : others

            // And the profile itself: a SMPTE package is plain 422 unless it
            // carries the Bv2.1 ExtensionMetadata triple. Assuming Bv2.1 would
            // enforce constraints the package never claimed and fill the
            // findings strip with violations of a spec it was never built to.
            project.profile = DCPProfile.detected(standard: first.standard,
                                                  declaresBv21: first.metadata.declaresBv21)
        }

        // The naming helper starts from its defaults, as for a new project:
        // it outlives the project, and the package's name is shown now.
        naming.reset()
        naming.start(from: project.cplMetadata)
        store = DCPProjectStore(project: project, tracks: tracks)
        // AFTER the store, never before.
        //
        // Held in memory for this session only — see `contentKeys`. Without it
        // an encrypted package imports fine and then plays as a black rectangle
        // with no audio, because every frame and every sound sample fails to
        // decrypt. That is what this line has always been for.
        //
        // It used to sit at the top of this method, where it read perfectly
        // well and did nothing: `store`'s didSet clears `contentKeys`, because
        // one project's keys are emphatically not another's. So the keys were
        // assigned, and then wiped eighty lines later by the assignment below —
        // and the very next statement opens the composition, which starts
        // playback, which asks for keys that are no longer there. The operator
        // sees "Couldn't extract this DCP's audio … the content key is missing"
        // on a package whose .keys.json is sitting right beside it.
        contentKeys = result.contentKeys
        // The Bin was empty after importing a package, which is absurd: the
        // package IS a pile of assets. Every reel's picture/sound/subtitle
        // reference becomes a pool entry, deduplicated by path — a 6-reel
        // reference-mode package points every reel at the same MXFs.
        for asset in AssetImportService.poolAssets(from: result, packageURL: url) {
            store?.addPoolAsset(asset)
        }
        // No fileURL: the DCP is a *source*, not the project's save location.
        // Forcing Save As stops an import silently overwriting something inside
        // the package folder.
        fileURL = nil
        // And nothing to save yet. The project is the package, read: opening
        // it again gives the same project, so replacing it loses nothing. It
        // was marked edited here, which made every import ask "Save the
        // changes?" on the way out — after playing it, after a cancelled
        // export, after nothing at all. What the operator does to it from here
        // goes through `markDirty`, and Update DCP clears it again for the
        // same reason: project and package agree.
        markClean()
        migrationWarnings = []

        // Open the first CPL. A mastering tool that imports a package and
        // shows a black rectangle until you find the Play button is asking you
        // to prove you meant it — and there is nothing else the player could
        // be showing.
        if let first = compositions.first { openComposition(first.uuid) }

        let reelCount = compositions.reduce(0) { $0 + $1.reels.count }
        let reelText = "\(reelCount)"
        show(String(localized: "Imported \(compositions.count) CPL(s), \(reelText) reel(s), \(sources.count) subtitle track(s)."))
    }

    // MARK: Opening our own projects

    func load(from url: URL) {
        do {
            let loaded = try DCPProjectArchive.open(from: url)
            let opened = DCPProjectStore(project: loaded.project, tracks: loaded.tracks)
            opened.fileManifest = loaded.manifest
            opened.preservedFields = loaded.preserved
            // The helper is not saved with a project; the previous one's film
            // title, territory and studio were offered for this one's name.
            naming.reset()
            naming.start(from: opened.project.cplMetadata)
            store = opened
            fileURL = url
            RecentProjects.shared.note(url)
            markClean()
            migrationWarnings = []
            dismissMessage()
            if loaded.upgradedFrom != nil {
                // The project in memory is no longer what is on disk. Keep the
                // original beside it before anything can overwrite it, say what
                // changed, and let Save write the new format.
                var notes = loaded.notes
                do {
                    let label = String(localized: "before AlphaDCP \(Self.appVersion)")
                    let backup = try DCPProjectArchive.keepOriginal(of: url, label: label)
                    let backupName = backup.lastPathComponent
                    notes.append(String(localized: "This project was saved by an earlier AlphaDCP. It is upgraded when you save; the original is kept as “\(backupName)”."))
                } catch {
                    let reason = error.localizedDescription
                    notes.append(String(localized: "This project was saved by an earlier AlphaDCP, and a copy of the original could not be kept beside it (\(reason)). Save it under a new name to keep the original."))
                }
                migrationWarnings = notes
                isDirty = true
                show(String(localized: "Project upgraded from an earlier AlphaDCP — see Migration notes."), duration: 10)
            }
            // Last, so that what it has to say (a locked CPL) is not dismissed.
            showOpenedProject()
        } catch {
            warn(error.localizedDescription, duration: 8)
        }
    }

    // MARK: Migrating a legacy AlphaSub project

    func importLegacyProject() {
        guard confirmReplacingProject() else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.alphaSubProject]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        loadLegacy(from: url)
    }

    /// Read a `.alphasub` — a zip archive whose `project.json` is the
    /// `SubtitleDocument` — and migrate its DCP state.
    func loadLegacy(from url: URL) {
        do {
            let document = try Self.readLegacyDocument(at: url)
            importLegacy(document, named: url.deletingPathExtension().lastPathComponent)
        } catch {
            warn(error.localizedDescription, duration: 8)
        }
    }

    func importLegacy(_ document: SubtitleDocument, named name: String) {
        let result = DCPProjectMigrator.migrate(document, title: name)
        naming.reset()
        naming.start(from: result.project.cplMetadata)
        store = DCPProjectStore(project: result.project, tracks: result.tracks)
        // Force Save As — the source .alphasub is never overwritten, so it stays
        // openable in 1.5.x and in AlphaSub.
        fileURL = nil
        isDirty = true
        migrationWarnings = result.warnings
        if result.warnings.isEmpty {
            show(String(localized: "Imported \(result.project.subtitleSources.count) subtitle track(s)."))
        }
        showOpenedProject()
    }

    /// Unpack with `ditto`, matching how AlphaSub writes these archives.
    private static func readLegacyDocument(at url: URL) throws -> SubtitleDocument {
        let fm = FileManager.default
        let staging = fm.temporaryDirectory
            .appendingPathComponent("alphadcp-import-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        proc.arguments = ["-x", "-k", url.path, staging.path]
        try proc.run()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else {
            throw ImportError.message(String(localized: "Couldn't unpack \(url.lastPathComponent)."))
        }

        let projectJSON = staging.appendingPathComponent("project.json")
        guard fm.fileExists(atPath: projectJSON.path) else {
            throw ImportError.message(String(localized: "That doesn't look like an AlphaSUB project (no project.json inside)."))
        }
        return try JSONDecoder().decode(SubtitleDocument.self,
                                        from: Data(contentsOf: projectJSON))
    }

    enum ImportError: LocalizedError {
        case message(String)
        var errorDescription: String? { if case .message(let m) = self { return m }; return nil }
    }

    /// Import a DCP and hand the raw reader result back, for callers that need
    /// the content keys — which are deliberately never stored in the project.
    @discardableResult
    func importDCPReturningResult(at url: URL) throws -> DCPPackageReader.ImportResult {
        let result = try DCPPackageReader.read(packageURL: url)
        applyImported(result, from: url)
        return result
    }
}

// MARK: - What an imported CPL says about itself

extension AlphaDCPModel {

    /// The project metadata for one imported composition: everything its CPL
    /// actually declared.
    ///
    /// These fields were being retyped by hand for a package that already
    /// stated them — and a retyped luminance or active area is a transcription
    /// error waiting to reach a projector.
    ///
    /// nil is copied as nil throughout: the CPL not saying something is not
    /// the same as it saying the default, and RDD 52 §8.6.1 wants the element
    /// omitted rather than emitted empty.
    static func cplMetadata(importedFrom composition: DCPComposition) -> DCPCPLMetadata {
        var metadata = DCPCPLMetadata()
        let source = composition.metadata
        // "Full content title" is ST 429-16's FullContentTitleText, so that is
        // what it is filled from. It used to take the CPL's ContentTitleText —
        // the DCNC name — and an Update DCP then wrote that 60-character name
        // over a package's own short title. A CPL with no metadata asset (InterOp,
        // plain 429-7) has only its title to offer, as before.
        let fullTitle = source.fullContentTitleText?.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = (fullTitle?.isEmpty == false) ? fullTitle : (composition.title.isEmpty ? nil : composition.title)
        metadata.contentTitleText = title
        metadata.annotationText = title
        metadata.contentKind = composition.contentKind

        metadata.contentVersionLabel = source.contentVersionLabelText
        metadata.releaseTerritory = source.releaseTerritory
        metadata.chain = source.chain
        metadata.distributor = source.distributor
        metadata.facility = source.facility
        metadata.mainSoundConfiguration = source.mainSoundConfiguration
        metadata.mainSoundSampleRateHz = source.mainSoundSampleRateHz
        metadata.mainPictureStoredWidth = source.mainPictureStoredWidth
        metadata.mainPictureStoredHeight = source.mainPictureStoredHeight
        // The active area is copied only as the CPL stated it. It is NOT
        // filled in from the raster here any more: the name's aspect field
        // (F-137, S-200) says more than the raster does, and a number written
        // into the project at import would outrank it for ever after. What a
        // CPL without the element is written with is decided when it is
        // written — see `DCPExportPlanner.resolvedPictureAreas`.
        metadata.mainPictureActiveWidth = source.mainPictureActiveWidth
        metadata.mainPictureActiveHeight = source.mainPictureActiveHeight
        // Only a CPL carrying the ST 429-16 metadata asset states the stored
        // area, and most SMPTE 429 and every InterOp package does not. The
        // picture asset still declares its geometry — the CPL's own
        // `ScreenAspectRatio`, e.g. "2048 858" — so the raster is filled from
        // the package rather than left for someone to retype from a spec
        // sheet. A decimal ratio ("1.85") says nothing about pixels and is
        // left alone.
        let areas = DCPExportPlanner.pictureAreas(metadata: metadata, composition: composition)
        metadata.mainPictureStoredWidth = areas.storedWidth
        metadata.mainPictureStoredHeight = areas.storedHeight
        // A CPL with no ST 429-16 VersionNumber (InterOp, plain 429-7) states
        // its version in its name alone: `FTR-2` is version 2, not the 1
        // every new CPL starts with. Stored as 1 it was held against the name.
        if let version = source.versionNumber {
            metadata.versionNumber = version
        } else if let stated = ISDCFNameParser.parse(composition.title).versionNumber {
            metadata.versionNumber = stated
        }
        if let ratings = source.ratings {
            metadata.ratings = ratings.map {
                DCPCPLMetadata.ContentRating(agency: $0.agency, rating: $0.rating)
            }
        }
        if let languages = source.mainSubtitleLanguageList {
            metadata.mainSubtitleLanguages = languages
        }
        // Luminance is only carried across in foot-lamberts, the unit the
        // field is named for. A CPL stating candelas would otherwise be
        // copied as if it were foot-lamberts — a 3.4x error in the one
        // number a projectionist checks.
        if let luminance = source.luminanceValue,
           (source.luminanceUnits ?? "foot-lambert").lowercased().hasPrefix("foot") {
            metadata.luminanceFootLamberts = luminance
        }
        return metadata
    }
}
