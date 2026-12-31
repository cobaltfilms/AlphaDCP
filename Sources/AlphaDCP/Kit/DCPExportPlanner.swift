import Foundation
import AlphaSubCore
import AlphaSubDCPNaming
import AlphaSubDCPRead
import AlphaSubDCPWrite

// MARK: - Export planning
//
// Turns a `DCPProject` (plus the in-memory cue content of its embedded
// sources) into a `DCPPackageWriter.Request`. Pure: nothing is written to
// disk and the writer is never invoked — building the request IS the product,
// which keeps the whole mapping unit-testable. The app calls
// `DCPPackageWriter.write(_:into:progress:)` separately.
//
// The rules encoded here are the ones whose violation produces a silently
// wrong package:
//
//   * `SubtitleVersion.reels` is POSITIONAL — one `ReelSubtitles` per
//     composition reel, in reel order, with `.absent()` for gaps. A short
//     array would shift every later reel's subtitles onto the wrong reel.
//   * Every track handed to the writer passes through
//     `DCPSubtitleStyle.applied(to:)` first. The exporters emit
//     `Track.metadata` verbatim and their absent-key fallbacks do NOT match
//     the UI defaults, so skipping the adapter rewrites the emitted XML
//     (see `MigrationByteIdentityTests`, the gate this must not break).
//   * A source whose origin is `.mxf` is a pre-wrapped asset: it becomes
//     `ReelSubtitles.passthrough(...)`, never a re-emission from cues.
//   * A `.compositionTime` source carries composition-relative cues, so it is
//     sliced per reel with `ReelMapper.sliceReel` (boundary-crossing cues are
//     split there and surface as `ReelSubtitles.warnings`). A `.reelLocal`
//     source's cues are already reel-relative and pass through unsliced. That
//     decision is `subtitleTiming(forSourceID:…)`, which the authoring panel
//     calls too — it used to ask the track's metadata instead, and the two
//     Export commands then wrote different packages from one project.

public enum DCPExportPlanner {

    /// A ready-to-write request plus the non-fatal problems found while
    /// planning (dangling references, subtitle gaps, degraded mappings).
    public struct Plan {
        public let request: DCPPackageWriter.Request
        public let warnings: [String]
        /// What a validator will call an ERROR, known before anything is
        /// written. Separate from `warnings` because the two deserve different
        /// treatment: a warning belongs in the report afterwards, and these
        /// belong in front of the operator while the export can still be
        /// stopped — a subtitle overrun found by ClairMeta costs a finished
        /// package, a QC pass and a re-export, for a cue that is usually a few
        /// frames long.
        public let blockers: [String]
        /// What makes the request unwritable as the project asks for it — an
        /// InterOp package marked to be encrypted. Unlike `blockers`, these
        /// are not confirmed past: the export is refused until the project
        /// changes.
        public let refusals: [String]
        /// The one entry of `warnings` that is a note to the export flow and
        /// not a defect of the project: signing was asked for, and a plan
        /// carries no certificate chain. It stays in `warnings` for the export
        /// report; a reader that wants only the project's own problems (the
        /// findings strip) leaves this one out by comparing against it —
        /// never by matching its wording, which is translated.
        public let signingWarning: String?
        /// Where each warning, blocker and refusal points, keyed by the message
        /// itself.
        ///
        /// The messages are sentences for people and are translated, so the
        /// composition and reel they are about cannot be read back out of
        /// them. The planner knows both at the moment it writes the sentence
        /// and records them here. A message with no entry is about the package
        /// as a whole.
        public let locations: [String: Location]

        public init(request: DCPPackageWriter.Request, warnings: [String],
                    blockers: [String] = [],
                    refusals: [String] = [],
                    signingWarning: String? = nil,
                    locations: [String: Location] = [:]) {
            self.request = request
            self.warnings = warnings
            self.blockers = blockers
            self.refusals = refusals
            self.signingWarning = signingWarning
            self.locations = locations
        }

        /// The composition and reel a warning, blocker or refusal is about;
        /// both nil for one about the package as a whole.
        public func location(of message: String) -> Location {
            locations[message] ?? Location()
        }
    }

    /// What a planner message is about. Either half may be unknown: a
    /// diverging edit rate belongs to a composition and to no reel.
    public struct Location: Equatable, Sendable {
        public var compositionID: UUID?
        /// 0-based.
        public var reelIndex: Int?

        public init(compositionID: UUID? = nil, reelIndex: Int? = nil) {
            self.compositionID = compositionID
            self.reelIndex = reelIndex
        }
    }

    public enum PlanError: Error, Equatable {
        /// The project has no compositions — there is nothing to build a CPL from.
        case noCompositions
        /// A composition with zero reels cannot produce a positional reel list.
        case compositionHasNoReels(index: Int)
        /// A reel holds essence wrapped at an edit rate the CPL does not state.
        case frameRateMismatch(details: [String])
    }

    // MARK: Frame-rate agreement

    /// Reel assets whose wrapped edit rate is not the composition's, one
    /// message each.
    ///
    /// A track file states its own edit rate and the CPL states the
    /// composition's, and every reel Duration is a count of the CPL's units.
    /// When the two disagree the numbers in the CPL describe a length the
    /// essence does not have: a server plays the reel short or long, or
    /// refuses the package. Nothing downstream reconciles them, and no option
    /// on the export panel changes it — which is why this refuses the export
    /// rather than asking, as the subtitle-overrun blockers do.
    ///
    /// SMPTE ST 429-2 §8.7 is the clause: "All essence tracks in a Composition
    /// shall have an identical Edit Rate." A `shall`, with no exception — so a
    /// 24 fps reel beside a 25 fps one is not a rare package, it is a
    /// malformed one, and ClairMeta reports it under the same clause
    /// (`check_cpl_reel_coherence`). §8.8 says the same of encoding parameters.
    ///
    /// EDIT rate, never frame rate: §8.3 gives stereoscopic picture "a frame
    /// rate of 48/1 and an edit rate equal to half the frame rate". Comparing
    /// frame rates would therefore flag every conformant 3D package.
    ///
    /// Sound is compared the same way, because a 429-3 sound track file is
    /// wrapped at the PICTURE edit rate — 25/1 in a 25 fps package, not
    /// 48000/1. A ref still carrying a sampling rate is therefore a loose WAV
    /// the routed writer will lay down itself, and is skipped rather than
    /// reported as a mismatch it is not.
    public static func frameRateMismatches(in composition: DCPComposition) -> [String] {
        let cn = composition.editRateNum, cd = composition.editRateDen
        guard cn > 0, cd > 0 else { return [] }
        var found: [String] = []
        for (index, reel) in composition.reels.enumerated() {
            let slots: [(DCPAssetKind, DCPAssetRef?)] = [
                (.picture, reel.picture), (.sound, reel.sound), (.subtitle, reel.subtitle),
            ]
            for (slot, ref) in slots {
                guard let ref else { continue }
                let n = ref.editRateNum, d = ref.editRateDen
                // An unset rate says nothing; an InterOp subtitle XML has none.
                guard n > 0, d > 0 else { continue }
                // A sampling rate, not a frame rate.
                guard Double(n) / Double(d) < 1000 else { continue }
                // Cross-multiplied, so 24/1 and 24000/1001 are the different
                // rates they really are rather than two roundings of 24.
                guard n * cd != cn * d else { continue }
                let reelNumber = "\(index + 1)"
                let assetRate = rateLabel(num: n, den: d)
                let compRate = rateLabel(num: cn, den: cd)
                // One key per slot rather than interpolating the slot noun:
                // interpolated, the English word survives into every
                // translation, and "Bobine 1 picture" is not French.
                switch slot {
                case .picture:
                    found.append(String(localized: "Reel \(reelNumber) picture is wrapped at \(assetRate) fps, but the composition is \(compRate) fps."))
                case .sound:
                    found.append(String(localized: "Reel \(reelNumber) sound is wrapped at \(assetRate) fps, but the composition is \(compRate) fps."))
                case .subtitle:
                    found.append(String(localized: "Reel \(reelNumber) subtitle is wrapped at \(assetRate) fps, but the composition is \(compRate) fps."))
                }
            }
        }
        return found
    }

    /// The Edit Rates SMPTE ST 429-2 §8.2 allows a composition to have:
    /// "The composition shall have an Edit Rate of 24/1, 25/1, 30/1, 48/1,
    /// 50/1 or 60/1."
    ///
    /// An enumerated list, so the fractional rates are not on it — 24000/1001
    /// is a broadcast rate, and a package carrying one is rejected downstream
    /// whatever else is right about it.
    static let permittedEditRates: [(num: Int, den: Int)] = [
        (24, 1), (25, 1), (30, 1), (48, 1), (50, 1), (60, 1),
    ]

    /// The composition's own Edit Rate, when ST 429-2 §8.2 does not list it.
    ///
    /// A warning, deliberately — not a refusal like the §8.7 rule. This app
    /// supports 23.976 as a first-class rate and always has; such packages
    /// exist, are asked for, and play on plenty of servers. §8.2 is still worth
    /// saying out loud, because the ones that refuse give no reason.
    public static func unsupportedEditRate(in composition: DCPComposition) -> String? {
        let n = composition.editRateNum, d = composition.editRateDen
        guard n > 0, d > 0 else { return nil }
        guard !permittedEditRates.contains(where: { $0.num * d == n * $0.den }) else { return nil }
        let rate = rateLabel(num: n, den: d)
        return String(localized: "The composition's edit rate is \(rate) fps, which SMPTE ST 429-2 §8.2 does not list — it allows 24, 25, 30, 48, 50 and 60. Some servers will refuse the package.")
    }

    /// "25", or "23.976" for the 1001-denominator rates.
    private static func rateLabel(num: Int, den: Int) -> String {
        guard den > 1 else { return "\(num)" }
        return String(format: "%.3f", Double(num) / Double(den))
    }

    // MARK: Updating a package in place

    /// The Request an in-place update builds its CPL from.
    ///
    /// Deliberately the planner's job rather than the caller's: the CPL written
    /// back into a package has to be the same CPL a full export would produce
    /// from the same project, or "update" would mean something different from
    /// "export" and the difference would only show up at QC.
    ///
    /// `soundChannels` is what the composition's sound track file actually
    /// holds, probed by the caller — this type opens no file. It decides
    /// MainSoundConfiguration exactly as it does for an export: a package from
    /// a grading suite states none, the element is required once the CPL
    /// carries its ST 429-16 metadata, and the writer's fallback is stereo. An
    /// update that left it to that fallback wrote "20/L,R" into the CPL of a
    /// 5.1 feature.
    public static func updateRequest(project: DCPProject,
                                     composition: DCPComposition,
                                     fallbackAspectField: String? = nil,
                                     soundChannels: Int? = nil,
                                     soundSampleRateHz: Int? = nil) -> DCPPackageWriter.Request {
        // This composition's own metadata. It was the project's — the first
        // CPL's — for every composition, so updating a package of two CPLs
        // wrote the first one's kind, version label and territory over the
        // second's.
        let metadata = project.cplMetadata(for: composition.uuid)
        var request = DCPPackageWriter.Request(
            packageName: composition.title,
            contentKind: metadata.contentKind,
            issuer: DCPIssuerName.resolve(composition.issuer),
            standard: composition.standard,
            sourceComposition: composition,
            // Reference: the essence is already in the package and is not being
            // written again. Nothing in this path opens a track file.
            mediaMode: .reference,
            versions: [],
            frameRate: FrameRate.closest(to: composition.editRate))
        // The essence over a hand-picked value, the routing over both — the
        // rule the export panel and the Metadata tab ask (`DCPSoundStatement`).
        // An update adds no silent track.
        request.metadata = compositionMetadata(from: project, composition: composition,
                                               packageName: composition.title,
                                               fallbackAspectField: fallbackAspectField,
                                               sound: DCPSoundInputs(measuredChannels: soundChannels,
                                                                     measuredSampleRateHz: soundSampleRateHz))
        request.profile = project.profile
        request.contentVersionLabel = metadata.contentVersionLabel
        // The same version of the same content: its ContentVersion Id stays.
        request.contentVersionID = composition.metadata.contentVersionId
        // And the same CompositionMetadataAsset: it describes this composition
        // and nothing about it is new. nil — an InterOp CPL, or a SMPTE one
        // that carried none — leaves the writer to mint one.
        request.compositionMetadataAssetID = composition.metadata.compositionMetadataAssetId
        request.ratings = ratings(from: metadata)
        request.mcaConfig = DCPAudioRouting.exportConfig(routing: project.audioRouting,
                                                        profile: project.profile)
        request.soundChannelConfig = DCPAudioRouting.channelAssignmentConfig(
            routing: project.audioRouting,
            profile: project.profile,
            labelled: request.mcaConfig != nil,
            assignment: project.effectiveSoundChannelAssignment)
        var warnings: [String] = []
        request.markers = markersForWriting(project: project,
                                            composition: composition,
                                            warnings: &warnings)
        return request
    }

    // MARK: Picture geometry
    //
    // ST 429-16 states the stored raster and the active rectangle as two
    // separate elements, and a CPL that carries them is stating facts about
    // its own essence. Both Request builders (this planner and the authoring
    // panel) resolve them HERE, because when they disagreed the package that
    // came out described a picture geometry the operator had never entered.

    /// The stored and active picture areas to write, in priority order:
    /// what the composition's metadata states, then what the picture asset
    /// itself declares (`ScreenAspectRatio`, e.g. "2048 858"), then nothing.
    ///
    /// A pair is only used when BOTH numbers are there — half a rectangle is
    /// not a rectangle, and 429-16 wants the element omitted rather than
    /// guessed at.
    ///
    /// The ACTIVE area has one more source, and it comes first unless someone
    /// typed the numbers: the DCNC aspect field of the CPL's name. `F-137`
    /// says a 1.37 image sits in the flat container, which in a 1998×1080
    /// raster is 1480×1080 — a fact the name states and neither the track
    /// file nor a CPL that merely repeats its raster does. `name` is the name
    /// the CPL is being written under; nil reads the composition's own title.
    ///
    /// Resolved here, at the moment a CPL is written, rather than copied into
    /// the project when the name changes: the copy was only made while the
    /// Export window happened to be open, so renaming a package and pressing
    /// Update DCP wrote the old name's area.
    public static func pictureAreas(metadata: DCPCPLMetadata,
                                    composition: DCPComposition?,
                                    name: String? = nil,
                                    fallbackAspectField: String? = nil)
        -> (storedWidth: Int?, storedHeight: Int?,
            activeWidth: Int?, activeHeight: Int?) {
        let resolved = resolvedPictureAreas(metadata: metadata, composition: composition, name: name,
                                            fallbackAspectField: fallbackAspectField)
        return (resolved.stored?.width, resolved.stored?.height,
                resolved.active?.width, resolved.active?.height)
    }

    /// Where an active area came from — what the metadata editor says beside
    /// the numbers, so nobody has to guess why they changed with the name.
    public enum ActiveAreaOrigin: Equatable, Sendable {
        /// Typed in, or declared by the imported CPL as something other than
        /// its raster.
        case stated
        /// Derived from the name's aspect field, e.g. "F-137".
        case name(aspectField: String)
        /// Nothing says otherwise: the stored raster.
        case storedRaster
    }

    public struct ResolvedPictureAreas: Equatable, Sendable {
        public var stored: Size?
        public var active: Size?
        public var activeOrigin: ActiveAreaOrigin
        /// What the name's aspect field implies inside the stored raster, when
        /// it implies anything — offered back to an operator who typed
        /// something else.
        public var activeFromName: Size?
        public var nameAspectField: String?

        public struct Size: Equatable, Sendable {
            public var width: Int
            public var height: Int
            public init(width: Int, height: Int) {
                self.width = width
                self.height = height
            }
        }
    }

    /// `fallbackAspectField` is the naming helper's aspect field (`F-137`),
    /// read only when the name itself states none. A new project's CPL is
    /// called "CPL 1" until it is exported under its DCNC name: without the
    /// fallback the Metadata tab and the player showed the raster while the
    /// Export window, which writes that DCNC name, wrote the name's area.
    public static func resolvedPictureAreas(metadata: DCPCPLMetadata,
                                            composition: DCPComposition?,
                                            name: String? = nil,
                                            fallbackAspectField: String? = nil) -> ResolvedPictureAreas {
        typealias Size = ResolvedPictureAreas.Size

        let declared = composition?.reels.first?.picture?.aspectRaw
            .flatMap { raw -> (Int, Int)? in
                let parts = raw.split(separator: " ").compactMap { Int($0) }
                return parts.count == 2 ? (parts[0], parts[1]) : nil
            }

        func pair(_ w: Int?, _ h: Int?) -> (Int, Int)? {
            guard let w, let h else { return nil }
            return (w, h)
        }

        // The name's aspect field, read by the convention's own grammar.
        let parsedName = ISDCFNameParser.parse(name ?? composition?.title ?? "")
        let aspectField = parsedName.aspect
            ?? fallbackAspectField.flatMap {
                ISDCFNameBuilder.isValidAspectField($0) ? $0.uppercased() : nil
            }

        // Stored raster: what the metadata states, then what the picture asset
        // declares, then — for a project with no picture yet — the DCI
        // container the name's letter and resolution field name.
        let container = aspectField.flatMap {
            ISDCFNameBuilder.pictureAreas(aspectField: $0,
                                          resolution: parsedName.resolution ?? "2K")?.stored
        }
        let stored = pair(metadata.mainPictureStoredWidth, metadata.mainPictureStoredHeight)
            ?? declared
            ?? container.map { ($0.width, $0.height) }

        // What the name implies INSIDE that raster. Only a field that carries
        // an image ratio says anything: `F` alone names the container, which
        // the raster already is.
        var fromName: (Int, Int)?
        if let aspectField, aspectField.contains("-"), let stored,
           let area = ISDCFNameBuilder.activeArea(aspectField: aspectField,
                                                  within: (stored.0, stored.1)) {
            fromName = (area.width, area.height)
        }

        let typed = pair(metadata.mainPictureActiveWidth, metadata.mainPictureActiveHeight)
        // Someone's own numbers are kept. With no record of who wrote them
        // (every project before the flag existed), an active area that differs
        // from the raster is a statement and one that repeats it is not.
        let isStated: Bool
        if let typed {
            // What the name-to-area rule wrote before it rounded to the
            // nearest even number (1478 for F-137, 856 lines for S-239). A
            // project holding exactly that was never typed by anyone: it is
            // the old arithmetic, and keeping it as "stated" would preserve
            // the very numbers the rule was corrected to stop writing.
            var isOldDerivation = false
            if let aspectField, let stored, let fromName, typed != fromName,
               let ratio = Self.ratio(ofAspectField: aspectField) {
                func floorEven(_ value: Double) -> Int { Int(value.rounded(.down)) / 2 * 2 }
                let old = ratio > Double(stored.0) / Double(stored.1)
                    ? (stored.0, floorEven(Double(stored.0) / ratio))
                    : (floorEven(Double(stored.1) * ratio), stored.1)
                isOldDerivation = typed == old
            }
            isStated = metadata.mainPictureActiveAreaIsManual
                ?? (!isOldDerivation && (stored.map { $0 != typed } ?? true))
        } else {
            isStated = false
        }

        let active: (Int, Int)?
        let origin: ActiveAreaOrigin
        if isStated, let typed {
            active = typed
            origin = .stated
        } else if let fromName, let aspectField {
            active = fromName
            origin = .name(aspectField: aspectField)
        } else {
            // The asset's own declaration and then the stored raster — which is
            // what a DCI master states, and what this wrote before the two were
            // told apart.
            active = typed ?? declared ?? stored
            origin = .storedRaster
        }

        return ResolvedPictureAreas(
            stored: stored.map { Size(width: $0.0, height: $0.1) },
            active: active.map { Size(width: $0.0, height: $0.1) },
            activeOrigin: origin,
            activeFromName: fromName.map { Size(width: $0.0, height: $0.1) },
            nameAspectField: aspectField)
    }

    /// The image ratio a DCNC aspect field states (`F-137` → 1.37), or nil
    /// when it names only a container.
    private static func ratio(ofAspectField field: String) -> Double? {
        let parts = field.split(separator: "-")
        guard parts.count == 2, let digits = Double(parts[1]), digits > 0 else { return nil }
        switch parts[1].count {
        case 1: return digits
        case 2: return digits / 10
        default: return digits / 100
        }
    }

    // MARK: Entry

    /// The package's name for a plan made without the app — the rule every
    /// path uses (`DCPPackageName.resolve`), over the names this planner
    /// writes its CPLs under. The app passes its own (`AlphaDCPModel.packageName`),
    /// which reads the same rule over the names the Export window writes.
    public static func packageName(of project: DCPProject) -> String {
        let combined = project.cplMetadata.contentTitleText ?? project.title
        let cplNames = project.compositions.map {
            project.cplNameOverrides[$0.uuid] ?? $0.title
        }
        let name = DCPPackageName.resolve(explicit: project.naming.manualOverride,
                                          cplNames: cplNames, combined: combined).name
        return name.isEmpty ? combined : name
    }

    /// - Parameter exportsVersionFile: OV/VF as the app's naming helper and
    ///   export window hold it, for the encryption verdict, so the Findings
    ///   strip asks `DCPExportEncryption.forExport` exactly what the export
    ///   window asks. Nil reads the project's own packaging.
    public static func plan(project: DCPProject,
                            tracks: [UUID: Track],
                            packageName: String,
                            exportsVersionFile: Bool? = nil) -> Result<Plan, PlanError> {
        guard !project.compositions.isEmpty else { return .failure(.noCompositions) }
        // Before anything else about the package is decided: essence that does
        // not run at the rate the CPL claims cannot be made into a valid one.
        let rateProblems = project.compositions.flatMap(frameRateMismatches(in:))
        guard rateProblems.isEmpty else {
            return .failure(.frameRateMismatch(details: rateProblems))
        }
        for (index, composition) in project.compositions.enumerated() {
            guard !composition.reels.isEmpty else {
                return .failure(.compositionHasNoReels(index: index))
            }
        }

        var warnings: [String] = []
        var locations: [String: Location] = [:]

        // The Request carries a single frame rate and (for VF) a single source
        // composition; the first composition is authoritative. Diverging edit
        // rates across compositions cannot be represented — say so rather than
        // silently retime the later ones.
        let first = project.compositions[0]
        // This planner opens no file, so nothing is measured: only the silent
        // track it is told to add, as wide as the routing — and, as in the
        // export panel, only to a composition with no sound of its own.
        let silentChannels = project.audioRouting?.containerChannelCount(for: project.profile)
            ?? project.packaging.silentChannels
        func plannedSound(_ composition: DCPComposition) -> DCPSoundInputs {
            DCPSoundInputs(silentTrackChannels: project.packaging.addSilentAudio
                           && DCPSoundInputs.addsSilentTrack(to: composition) ? silentChannels : nil)
        }
        let frameRate = self.frameRate(editRateNum: first.editRateNum,
                                       editRateDen: first.editRateDen)
        for composition in project.compositions.dropFirst()
        where composition.editRateNum != first.editRateNum
                || composition.editRateDen != first.editRateDen {
            // Rates as text: an Int in a localized string is grouped for the
            // locale, and 24000/1001 must not come out as "24 000/1 001".
            let title = composition.title
            let ownRate = "\(composition.editRateNum)/\(composition.editRateDen)"
            let packageRate = "\(first.editRateNum)/\(first.editRateDen)"
            let message = String(localized: "Composition “\(title)” has edit rate \(ownRate), but the package uses \(packageRate) (the first composition's).")
            warnings.append(message)
            locations[message] = Location(compositionID: composition.uuid)
        }

        // Said, not enforced: §8.2's list does not include the fractional
        // rates this app supports on purpose. A server that refuses one gives
        // no reason, so the reason belongs here.
        for composition in project.compositions {
            guard let message = unsupportedEditRate(in: composition) else { continue }
            // The sentence names the rate and not the composition, so two
            // compositions at one unlisted rate say the same thing; it then
            // belongs to neither, and stays with the package.
            locations[message] = warnings.contains(message)
                ? nil : Location(compositionID: composition.uuid)
            warnings.append(message)
        }

        // Packaging: VF references the imported OV's media; OV copies it
        // (moot for a subtitle-only OV, where sourceComposition is nil).
        let isVF = project.packaging.packageType == .vf
        var sourceComposition: DCPComposition? = nil
        if isVF {
            sourceComposition = first
            if project.compositions.count > 1 {
                let title = first.title
                let message = String(localized: "A VF package references one source composition; every CPL will reference the media of “\(title)”.")
                warnings.append(message)
                locations[message] = Location(compositionID: first.uuid)
            }
        }

        // The project's encryption choice, read through the same rule the
        // export window and the main window's badges use: an encrypted OV is
        // rewrapped (copied track files would ship in the clear), and asked
        // for and impossible is a refusal — the writer would ignore the flag
        // for InterOp and write a clear package.
        let encryption = DCPExportEncryption.forExport(
            project: project, wantsVersionFile: exportsVersionFile ?? isVF)
        var refusals: [String] = []
        if encryption.refusal == .interop {
            refusals.append(String(localized: "This project is marked to be encrypted at export, but an InterOp package cannot be encrypted. Switch the standard to SMPTE, or turn encryption off."))
        }
        // A conformed video beside its own sound: the two drift apart, and
        // nothing chosen at export brings them back (`DCPConformedSound`).
        for composition in project.compositions {
            for finding in DCPConformedSound.findings(in: composition, project: project) {
                refusals.append(finding.message)
                locations[finding.message] = Location(compositionID: composition.uuid,
                                                      reelIndex: finding.reelIndex)
            }
        }

        // The planner holds no certificate chain — the caller attaches one.
        var signingWarning: String?
        if project.packaging.signPackage {
            let message = String(localized: "Package signing is requested, but planning carries no certificate chain — attach a DCPSigner to the request before writing.")
            warnings.append(message)
            signingWarning = message
        }

        // The audio routing, when the project has one, is the single source of
        // truth for the CPL's MainSoundConfiguration (see compositionMetadata),
        // for the channel count of a generated track, and — since the routed
        // PCM writer landed — for the essence itself.
        //
        // It used to warn here that the audio could not be written at all, and
        // the package shipped silence under a CPL describing the routing. That
        // is the CPL-versus-essence mismatch this app rejects in other
        // vendors' packages, and it is now simply written.
        //
        // Its SOURCES never reach the export. Import Audio wraps them into a
        // sound track file that the operator places on reels; writing them
        // again here filled every reel without sound with the same mix — the
        // opening's stems on the feature reel too.
        if let routing = project.audioRouting {
            warnings.append(contentsOf: routing.validate(for: project.profile))
        }

        // Reels whose own subtitle cannot reach this package: said before
        // the write, with the overruns, never left to a warning afterwards.
        var undeliverable: [String] = []
        let versions = project.compositions.map {
            version(for: $0, project: project, tracks: tracks,
                    packageName: packageName, warnings: &warnings,
                    undeliverable: &undeliverable, locations: &locations)
        }

        let issuer = DCPIssuerName.resolve(first.issuer)
        var request = DCPPackageWriter.Request(
            packageName: packageName,
            contentKind: project.cplMetadata.contentKind,
            issuer: issuer,
            standard: project.standard,
            sourceComposition: sourceComposition,
            // Every sound on a reel is a track file now (Import Audio wraps
            // WAVs at import), so an OV can always be copied.
            mediaMode: isVF ? .reference
                : encryption.mediaMode(chosen: .copy, enforcesBv21: false,
                                       essenceIsAllLinked: false, hasSourceMedia: true),
            versions: versions,
            frameRate: frameRate,
            // A generated silent track must be as wide as the container the
            // routing describes (7.1 DS needs 12 channels, not 6), or the
            // silent MXF would contradict the routing-derived
            // MainSoundConfiguration in the same CPL.
            silentAudioChannels: project.packaging.addSilentAudio
                ? (project.audioRouting?.containerChannelCount(for: project.profile)
                   ?? project.packaging.silentChannels) : nil,
            metadata: compositionMetadata(from: project, composition: first,
                                          packageName: packageName, sound: plannedSound(first)),
            encrypt: encryption.isEncrypting)
        request.ratings = ratings(from: project.cplMetadata)
        // The first CPL's metadata under the name IT is written with — the
        // active area follows that name, not the package folder's.
        if let firstVersion = request.versions.first {
            request.versions[0].metadata = compositionMetadata(
                from: project, composition: first, packageName: firstVersion.cplName,
                sound: plannedSound(first))
        }
        // Every CPL after the first states its own ratings and ST 429-16
        // metadata — they are per composition playlist, not per package. Its
        // kind and version label only when it has metadata of its own: one
        // that never got any keeps reading the first CPL's, as it always did.
        for index in request.versions.indices.dropFirst()
        where project.compositions.indices.contains(index) {
            let composition = project.compositions[index]
            let own = project.cplMetadata(for: composition.uuid)
            if project.compositionMetadata?[composition.uuid] != nil {
                request.versions[index].contentKind = own.contentKind
                // An empty label means "this CPL's own name", not the first
                // CPL's label — which is what falling through to the request
                // would write.
                request.versions[index].contentVersionLabel =
                    own.contentVersionLabel ?? request.versions[index].cplName
            }
            request.versions[index].ratings = ratings(from: own)
            request.versions[index].metadata = compositionMetadata(
                from: project, composition: composition,
                packageName: request.versions[index].cplName,
                sound: plannedSound(composition))
        }
        request.profile = project.profile
        // The label the operator (or the imported CPL) states. Nil keeps the
        // CPL's own name, which is what shipped before this field was wired up
        // — it existed in the editor and reached no XML at all.
        request.contentVersionLabel = project.cplMetadata.contentVersionLabel
        // Derived from the routing, never hand-written: the labels in the MXF
        // and MainSoundConfiguration in the CPL then describe one layout by
        // construction rather than by two people remembering the same thing.
        request.soundChannelContainer =
            project.profile.enforcesBv21 ? DCPAudioRouting.totalChannels : nil
        request.mcaConfig = DCPAudioRouting.exportConfig(
            routing: project.audioRouting, profile: project.profile)
        // What the file declares in ChannelAssignment. Unlabelled, only the
        // routing can tell 7.1 DS from 7.1 SDDS: both are eight channels and
        // the essence says nothing (without a routing the writer derives it
        // from the count, which is right for every layout but the SDDS one).
        // Labelled, it is the profile that decides — Configuration 4 is RDD
        // 52's pairing and Configuration 6 is ST 429-2's.
        request.soundChannelConfig = DCPAudioRouting.channelAssignmentConfig(
            routing: project.audioRouting,
            profile: project.profile,
            labelled: request.mcaConfig != nil,
            assignment: project.effectiveSoundChannelAssignment)
        if let routing = project.audioRouting, routing.useMCA,
           project.profile.allowsMCALabelling,
           !routing.mcaLabellingIsComplete(for: project.profile) {
            warnings.append(String(localized: "A 2.0 routing cannot carry a soundfield group: this asdcplib has no “20” label, so the channels are labelled individually and no soundfield group is written."))
        }
        request.markers = markersForWriting(project: project,
                                            composition: sourceComposition ?? first,
                                            warnings: &warnings,
                                            locations: &locations)

        // Asked of the finished request, so the reel durations are exactly the
        // ones the CPL will carry — the writer answers the same question with
        // the same function, and would otherwise be a second opinion.
        let overruns = DCPPackageWriter.subtitleOverruns(in: request)
        for overrun in overruns {
            // An overrun names its CPL, not its composition. Versions are one
            // per composition, in order — so the name finds the composition
            // whenever it is the only version called that.
            let named = request.versions.indices.filter {
                request.versions[$0].cplName == overrun.cplName
            }
            let compositionID = named.count == 1 && project.compositions.indices.contains(named[0])
                ? project.compositions[named[0]].uuid : nil
            locations[overrun.message] = Location(compositionID: compositionID,
                                                  reelIndex: overrun.reelIndex)
        }
        let blockers = undeliverable + overruns.map(\.message)

        return .success(Plan(request: request, warnings: warnings, blockers: blockers,
                             refusals: refusals,
                             signingWarning: signingWarning, locations: locations))
    }

    /// Marker sets for the composition being written, keyed by reel index.
    ///
    /// Only the sets belonging to THIS composition are written. `markers` is a
    /// project-wide array carrying a `compositionID`, so a project with two
    /// CPLs would otherwise stamp the second CPL's markers onto the first —
    /// silently, because both are valid marker sets and nothing downstream can
    /// tell they belong somewhere else.
    ///
    /// Markers are ST 429-7, so an InterOp package cannot carry them. Dropping
    /// them silently would be the wrong kind of quiet: the operator placed
    /// them deliberately, so say they are not going out.
    /// Internal, not private: the DCP authoring panel builds its own
    /// `Request` and must use the SAME rule. It did not, and the result was a
    /// package that carried no `MainMarkers` at all while the planner's tests
    /// said markers worked — the two paths diverged silently, which is the
    /// whole reason this is one function.
    public static func markersForWriting(
        project: DCPProject,
        composition: DCPComposition,
        warnings: inout [String]
    ) -> [Int: DCPMarkerSet] {
        var locations: [String: Location] = [:]
        return markersForWriting(project: project, composition: composition,
                                 warnings: &warnings, locations: &locations)
    }

    /// The same rule, also recording what each warning is about (see
    /// `Plan.locations`).
    public static func markersForWriting(
        project: DCPProject,
        composition: DCPComposition,
        warnings: inout [String],
        locations: inout [String: Location]
    ) -> [Int: DCPMarkerSet] {
        let mine = project.markers.filter {
            $0.compositionID == composition.uuid && !$0.markers.isEmpty
        }
        guard !mine.isEmpty else { return [:] }

        if project.standard != .smpte {
            let markers = "\(mine.reduce(0) { $0 + $1.markers.count })"
            let message = String(localized: "\(markers) marker(s) will not be written: markers are a SMPTE ST 429-7 feature and this package is InterOp.")
            warnings.append(message)
            locations[message] = Location(compositionID: composition.uuid)
            return [:]
        }

        var byReel: [Int: DCPMarkerSet] = [:]
        for set in mine {
            guard composition.reels.indices.contains(set.reelIndex) else {
                let reel = "\(set.reelIndex + 1)"
                let reels = "\(composition.reels.count)"
                let message = String(localized: "Markers on reel \(reel) were dropped: the composition has \(reels) reel(s).")
                warnings.append(message)
                locations[message] = Location(compositionID: composition.uuid,
                                              reelIndex: set.reelIndex)
                continue
            }
            // Two sets for one reel is a data error rather than a merge: the
            // store keys them by reel, so it means the project is inconsistent.
            // Concatenating is the recoverable reading.
            if var existing = byReel[set.reelIndex] {
                existing.markers.append(contentsOf: set.markers)
                byReel[set.reelIndex] = existing
            } else {
                byReel[set.reelIndex] = set
            }
        }

        // ST 429-2 §9.9: no marker Offset may exceed its reel. One left past
        // the end — the reel was trimmed after the marker was placed — is
        // repaired the way an imported one is (`clampMarkersToReels`): moved
        // to the reel's last frame, and said so, rather than written out of
        // range. The writer only guards the other end (negative offsets).
        var clamped = 0
        for (reelIndex, set) in byReel {
            let lastFrame = composition.reels[reelIndex].durationEditUnits - 1
            guard lastFrame >= 0 else { continue }
            var repaired = set
            for i in repaired.markers.indices where repaired.markers[i].offsetEditUnits > lastFrame {
                repaired.markers[i].offsetEditUnits = lastFrame
                clamped += 1
            }
            byReel[reelIndex] = repaired
        }
        if clamped > 0 {
            let markers = "\(clamped)"
            let message = String(localized: "\(markers) marker(s) sat past the end of their reel and were moved to its last frame.")
            warnings.append(message)
            locations[message] = Location(compositionID: composition.uuid)
        }
        return byReel
    }

    // MARK: One version per composition

    private static func version(for composition: DCPComposition,
                                project: DCPProject,
                                tracks: [UUID: Track],
                                packageName: String,
                                warnings: inout [String],
                                undeliverable: inout [String],
                                locations: inout [String: Location]) -> DCPPackageWriter.SubtitleVersion {
        let reelDurations = composition.reels.map(\.durationEditUnits)
        let reels = composition.reels.enumerated().map { index, reel in
            reelSubtitles(for: reel, reelIndex: index, of: composition,
                          reelDurations: reelDurations, project: project,
                          tracks: tracks, warnings: &warnings,
                          undeliverable: &undeliverable, locations: &locations)
        }

        // What the reels ACTUALLY carry, which is not the same as what this
        // project authors. A subtitle imported from a source package has no
        // `sourceTrackID` — it ships verbatim — so it makes `ReelSubtitles`
        // absent while the reel plainly has a MainSubtitle. Reporting "this
        // CPL carries no MainSubtitle" about a package whose every reel shows
        // a subtitle asset in the outline is simply false, and a findings
        // strip that says false things is one people stop reading.
        let reelsWithAnySubtitle = composition.reels.filter { $0.subtitle != nil }.count

        if reelsWithAnySubtitle == 0 {
            // Deliberately NOT a warning. A composition with no subtitles is
            // an ordinary deliverable — the picture-and-sound OV, the "XX"
            // version — and flagging it every time trains people to ignore the
            // findings strip, which is where the real problems appear.
        } else if reelsWithAnySubtitle < composition.reels.count {
            // A genuine inconsistency: RDD 52 §8.3.1 wants MainSubtitle on all
            // reels if it is on any.
            for (index, reel) in composition.reels.enumerated() where reel.subtitle == nil {
                let title = composition.title
                let reelNumber = "\(index + 1)"
                let message = String(localized: "“\(title)” reel \(reelNumber) has no subtitle, but other reels do — RDD 52 §8.3.1 expects MainSubtitle on every reel.")
                warnings.append(message)
                locations[message] = Location(compositionID: composition.uuid, reelIndex: index)
            }
        }

        let cplName = project.cplNameOverrides[composition.uuid]
            ?? (composition.title.isEmpty ? packageName : composition.title)
        return DCPPackageWriter.SubtitleVersion(cplName: cplName, reels: reels)
    }

    // MARK: How a reel's subtitles are timed

    /// What has to happen to a reel's subtitle cues before they are written.
    public enum SubtitleTiming: Equatable, Sendable {
        /// Cue times already start at the reel's own zero — write them through.
        case reelLocal
        /// Cue times are composition-relative — slice to the reel's window and
        /// rebase to reel-local time.
        case sliceFromCompositionTime
    }

    /// The one rule for that question.
    ///
    /// Public for the same reason as `markersForWriting`: the DCP authoring
    /// panel builds its own `Request`, and it asked a DIFFERENT question. It
    /// branched on the track's `dcp_reel_local` metadata while this branched on
    /// the source's `binding`, so one project could ship two differently-timed
    /// packages depending on which Export the operator reached for — a reel-2
    /// track sliced by one and passed through whole by the other. The
    /// disagreement also blocked the handoff writer from stamping the binding
    /// onto a track sent to AlphaSUB, because the returning stamp would have
    /// changed which path the panel took (see
    /// `doc/to-do/17-reel-timebase-in-alphasub.md`).
    ///
    /// The SOURCE's binding is the authority. It is the spelling the store
    /// maintains as an invariant (`assign` / `unassignReel` / `bind`), the one
    /// the player draws from (`SubtitleTimebase`), and the one the legacy
    /// metadata is decoded into exactly once — on import
    /// (`AlphaDCPModel.importedBinding`) or on migration
    /// (`DCPProjectMigrator.binding`). A track's own metadata is a projection
    /// of it, never a second opinion.
    ///
    /// An id with no source left in the project slices: cues of unknown
    /// provenance clipped to the reel are recoverable, a whole film's cues
    /// emitted into one reel is not.
    public static func subtitleTiming(forSourceID id: UUID,
                                      in project: DCPProject,
                                      composition: DCPComposition,
                                      reelIndex: Int,
                                      warnings: inout [String]) -> SubtitleTiming {
        var locations: [String: Location] = [:]
        return subtitleTiming(forSourceID: id, in: project, composition: composition,
                              reelIndex: reelIndex, warnings: &warnings,
                              locations: &locations)
    }

    /// The same rule, also recording what its warning is about (see
    /// `Plan.locations`).
    public static func subtitleTiming(forSourceID id: UUID,
                                      in project: DCPProject,
                                      composition: DCPComposition,
                                      reelIndex: Int,
                                      warnings: inout [String],
                                      locations: inout [String: Location]) -> SubtitleTiming {
        guard let source = project.subtitleSource(id) else { return .sliceFromCompositionTime }
        switch source.binding {
        case .compositionTime:
            return .sliceFromCompositionTime
        case .reelLocal(let compositionID, let boundReel):
            // A binding naming a different reel than the one referencing the
            // source is inconsistent — keep the reel's reference authoritative
            // (rule: the reel names its source) and warn rather than guess at a
            // retiming.
            if compositionID != composition.uuid || boundReel != reelIndex {
                let sourceName = source.name
                let bound = "\(boundReel + 1)"
                let naming = "\(reelIndex + 1)"
                let title = composition.title
                let message = String(localized: "Subtitle source “\(sourceName)” is bound to reel \(bound) but is named by reel \(naming) of “\(title)” — exported with its reel-local times unchanged.")
                warnings.append(message)
                // The reel that names the source: that is where the operator
                // has to go, whichever reel the binding says.
                locations[message] = Location(compositionID: composition.uuid,
                                              reelIndex: reelIndex)
            }
            return .reelLocal
        }
    }

    // MARK: One ReelSubtitles per reel, positionally

    private static func reelSubtitles(for reel: DCPReel,
                                      reelIndex: Int,
                                      of composition: DCPComposition,
                                      reelDurations: [Int],
                                      project: DCPProject,
                                      tracks: [UUID: Track],
                                      warnings: inout [String],
                                      undeliverable: inout [String],
                                      locations: inout [String: Location]) -> DCPPackageWriter.ReelSubtitles {
        guard let slot = reel.subtitle else { return .absent() }
        let here = Location(compositionID: composition.uuid, reelIndex: reelIndex)
        let title = composition.title
        let reelNumber = "\(reelIndex + 1)"
        // The reel's own file — an imported package's subtitle — or a project
        // track: `DCPReelSubtitleCarriage` decides, for this planner and for
        // the authoring panel alike. This used to answer "absent" for every
        // slot without a project track, so an imported subtitle was dropped
        // from the plan without a word.
        let sourceID: UUID
        var ownFont: Data?
        switch DCPReelSubtitleCarriage.decide(reel: reel, of: composition, in: project,
                                              standard: project.standard,
                                              loadedTrackIDs: Set(tracks.keys)) {
        case .absent:
            return .absent()
        case .projectTrack(let id):
            sourceID = id
        case .passthroughMXF(let path):
            // The CPL of an imported package states no subtitle language on
            // the asset; the composition's own (from its ISDCF name) fills in.
            let bcp47 = composition.language.flatMap { ISDCFLanguageTable.bcp47(forDCNCTag: $0) }
            return .passthrough(mxf: URL(fileURLWithPath: path),
                                assetUUID: slot.uuid,
                                duration: reel.durationEditUnits,
                                language: slot.language ?? bcp47)
        case .importedTrack(let id, let path, let converted):
            sourceID = id
            ownFont = DCPReelSubtitleCarriage.ownFont(forAssetAt: path)
            if converted {
                let message = DCPReelSubtitleCarriage.conversionWarning(
                    compositionTitle: composition.title, reelIndex: reelIndex,
                    assetIsMXF: DCPReelSubtitleCarriage.isMXF(atPath: path))
                warnings.append(message)
                locations[message] = here
            }
        case .undeliverable(_, let assetIsMXF):
            let message = DCPReelSubtitleCarriage.undeliverableMessage(
                compositionTitle: composition.title, reelIndex: reelIndex,
                assetIsMXF: assetIsMXF, standard: project.standard)
            undeliverable.append(message)
            locations[message] = here
            return .absent()
        }
        guard let source = project.subtitleSource(sourceID) else {
            let message = String(localized: "“\(title)” reel \(reelNumber) names a subtitle source that no longer exists — the reel exports without subtitles.")
            warnings.append(message)
            locations[message] = here
            return .absent()
        }

        // A pre-wrapped 429-5 MXF ships verbatim under its own asset identity.
        // Re-emitting it from cues would re-encode someone else's wrapped MXF —
        // exactly the silent alteration this codebase guards against.
        if case .mxf(let path) = source.origin {
            return .passthrough(mxf: URL(fileURLWithPath: path),
                                assetUUID: slot.uuid,
                                duration: slot.duration,
                                language: source.language.isEmpty ? nil : source.language)
        }

        guard let track = tracks[sourceID] else {
            let sourceName = source.name
            let message = String(localized: "Subtitle source “\(sourceName)” has no loaded content — “\(title)” reel \(reelNumber) exports without subtitles.")
            warnings.append(message)
            locations[message] = here
            return .absent()
        }

        // CRITICAL: project the style onto the track BEFORE the writer sees it.
        // The exporters emit these metadata values verbatim, and omitting a key
        // is not the same as writing its default.
        let styled = source.style.applied(to: track)

        switch subtitleTiming(forSourceID: sourceID, in: project, composition: composition,
                              reelIndex: reelIndex, warnings: &warnings,
                              locations: &locations) {
        case .sliceFromCompositionTime:
            // Cues are composition-relative: slice to this reel's window and
            // rebase to reel-local time. Boundary-crossing cues are split by
            // ReelMapper and reported in the reel's own warnings.
            var sliced = ReelMapper.sliceReel(track: styled,
                                              reelDurations: reelDurations,
                                              editRate: composition.editRate,
                                              reelIndex: reelIndex)
            sliced.warnings = sliced.warnings.map { warning in
                String(localized: "“\(title)” reel \(reelNumber): \(warning)")
            }
            return DCPPackageWriter.ReelSubtitles(
                track: DCPPackageWriter.rebasedForExport(sliced.track),
                warnings: sliced.warnings, fontData: ownFont)

        case .reelLocal:
            // Cues are already reel-relative — nothing to slice or shift.
            return DCPPackageWriter.ReelSubtitles(
                track: DCPPackageWriter.rebasedForExport(styled), fontData: ownFont)
        }
    }

    // MARK: Metadata / rate mapping

    /// ST 429-16 CompositionMetadataAsset. `nil` project fields stay `nil` so
    /// the writer omits the element, per RDD 52 §8.6.1 (an unknown value is
    /// signalled by absence, not by an empty element).
    /// ST 429-7 `ContentKind` for a DCNC content-type code (`FTR`, `TLR`…),
    /// or nil for a code the standard has no kind for — the caller then keeps
    /// the kind the project states rather than inventing one.
    ///
    /// Table 2 of ST 429-7 and its Amendment 1; only the head of the field is
    /// read, so `FTR-2-3D` is a feature.
    public static func contentKind(forDCNCType type: String) -> String? {
        let head = type.split(separator: "-").first.map { $0.uppercased() } ?? ""
        switch head {
        case "FTR": return "feature"
        case "TLR": return "trailer"
        case "TSR": return "teaser"
        case "RTG": return "rating"
        case "POL": return "policy"
        case "PSA": return "psa"
        case "ADV": return "advertisement"
        case "SHR": return "short"
        case "XSN": return "transitional"
        case "TST": return "test"
        case "EPS": return "episode"
        case "PRO": return "promo"
        case "CLP": return "clip"
        case "HLT": return "highlights"
        case "EVT": return "event"
        case "STR": return "stereocard"
        default: return nil
        }
    }

    /// The RatingList a composition's metadata describes.
    public static func ratings(from metadata: DCPCPLMetadata) -> [DCPPackageWriter.ContentRating] {
        metadata.ratings.map { DCPPackageWriter.ContentRating(agency: $0.agency, rating: $0.rating) }
    }

    /// Public rather than private: the authoring panel builds its own
    /// Request and must describe a composition exactly as this does.
    public static func compositionMetadata(from project: DCPProject,
                                           composition: DCPComposition?,
                                           packageName: String,
                                           fallbackAspectField: String? = nil,
                                           sound: DCPSoundInputs = DCPSoundInputs()) -> DCPPackageWriter.CompositionMetadata {
        let metadata = project.cplMetadata(for: composition?.uuid)
        // The name the CPL is written under decides the active area, so it is
        // the one handed in — not the composition's title, which an export
        // under a new DCNC name no longer matches.
        let areas = pictureAreas(metadata: metadata,
                                 composition: composition ?? project.compositions.first,
                                 name: packageName,
                                 fallbackAspectField: fallbackAspectField)
        var result = baseCompositionMetadata(metadata, project: project,
                                             packageName: packageName, areas: areas)
        let statement = DCPSoundStatement.resolve(project: project, metadata: metadata, inputs: sound)
        result.mainSoundConfig = statement.configuration
        result.mainSoundSampleRateHz = statement.sampleRateHz
        // The subtitle track's own language is written first by the writer;
        // these are the ones the composition ADDS to it. `mainSubtitleLanguages`
        // is deliberately not among them: it is filled at import from the
        // package's old list, and writing it would put a replaced subtitle's
        // language back into the CPL beside the new one.
        result.additionalSubtitleLanguages = metadata.additionalSubtitleLanguages
        return result
    }

    private static func baseCompositionMetadata(
        _ metadata: DCPCPLMetadata, project: DCPProject, packageName: String,
        areas: (storedWidth: Int?, storedHeight: Int?, activeWidth: Int?, activeHeight: Int?)
    ) -> DCPPackageWriter.CompositionMetadata {
        return DCPPackageWriter.CompositionMetadata(
            fullContentTitle: metadata.contentTitleText ?? packageName,
            // AlphaShared's writer rule: the stored value trimmed, a registry
            // name code written as its CPL tag (INT as 001, UK as GB); any
            // other misspelling is flagged in the Metadata tab, not rewritten.
            releaseTerritory: DCPReleaseTerritory.written(metadata.releaseTerritory),
            versionNumber: metadata.versionNumber,
            chain: metadata.chain,
            distributor: metadata.distributor,
            facility: metadata.facility,
            luminanceFootLamberts: metadata.luminanceFootLamberts ?? 14,
            // The sound is DCPSoundStatement's, set by the caller.
            pictureWidth: areas.storedWidth,
            pictureHeight: areas.storedHeight,
            activePictureWidth: areas.activeWidth,
            activePictureHeight: areas.activeHeight)
    }

    /// Composition edit rate → `FrameRate`. Integer rates map directly;
    /// 1001-denominator rates map to their pulldown case. Unknown rates fall
    /// back to 24 fps, the DCI default.
    /// Internal rather than private: `DCPSubtitleConformance` measures cue
    /// durations in the clock the package will actually run at, and two
    /// different edit-rate mappings would mean the findings strip and the
    /// export disagreed about what 15 frames is.
    static func frameRate(editRateNum: Int, editRateDen: Int) -> FrameRate {
        if editRateDen == 1001 {
            switch editRateNum {
            case 24000: return .fps23_976
            case 30000: return .fps29_97_ndf
            case 48000: return .fps47_952
            case 60000: return .fps59_94_ndf
            default: break
            }
        }
        switch editRateNum {
        case 25: return .fps25
        case 30: return .fps30
        case 48: return .fps48
        case 50: return .fps50
        case 60: return .fps60
        default: return .fps24
        }
    }
}

// MARK: - The picture areas a composition is shown and written with

extension DCPProject {

    /// The stored and active picture areas of `composition`, as its CPL will
    /// state them — the project's metadata for that composition, the name's
    /// aspect field, then the picture asset's own declaration.
    ///
    /// The player, the detached windows, the SDI output and the video export
    /// each read the IMPORTED CPL's numbers instead, so an active area edited
    /// in the metadata tab (or implied by a new name) moved the subtitles in
    /// the exported package and nowhere on screen. One answer, asked here.
    public func pictureAreas(for composition: DCPComposition?,
                             fallbackAspectField: String? = nil) -> (stored: CGSize, active: CGSize)? {
        let resolved = DCPExportPlanner.resolvedPictureAreas(
            metadata: cplMetadata(for: composition?.uuid),
            composition: composition,
            fallbackAspectField: fallbackAspectField)
        guard let stored = resolved.stored, let active = resolved.active,
              stored.width > 0, stored.height > 0, active.width > 0, active.height > 0
        else { return nil }
        return (CGSize(width: stored.width, height: stored.height),
                CGSize(width: active.width, height: active.height))
    }
}
