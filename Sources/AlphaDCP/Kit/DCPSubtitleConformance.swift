import Foundation
import AlphaSubCore
import AlphaSubFormats
import AlphaSubDCPNaming

// MARK: - Subtitle conformance, checked on the content rather than the package
//
// easyDCP warned on a finished package: "Timed Text Spots shall have a minimum
// duration of 15 frames and a gap of at least two frames inbetween each
// other" — three spots too short in a composition that had already been
// written, hashed, wrapped and delivered. Everything needed to say that was
// present the moment the subtitle asset was imported.
//
// So this runs on the CUES, not on the built package: every subtitle source in
// the project, every time the project changes. Importing an asset changes the
// project, which means the finding appears at import without anything having
// to remember to ask.
//
// The rules themselves are not reimplemented here. `ConformanceValidator`
// already owns the DCP spec (52 characters per line, 15-frame minimum spot,
// 2-frame minimum gap) and is shared with AlphaSUB's export gate, so both apps
// answer the same question the same way. This type is the adapter: pick the
// right format spec, run it per cue, and attach the source identity that the
// validator — which knows nothing about DCP projects — cannot.

public enum DCPSubtitleConformance {

    /// One conformance problem, located precisely enough to act on.
    public struct Issue: Identifiable, Hashable, Sendable {

        public enum Severity: String, Hashable, Sendable {
            case error
            case warning
            /// Not a fault: what a check could not look at
            /// (`ConformanceKind.isInformation`). Never counted as a problem.
            case information
        }

        public var id: String { "\(sourceID)-\(kind)-\(cueNumbers.first ?? 0)" }

        public let sourceID: UUID
        public let sourceName: String
        /// The composition this source belongs to, when known — so clicking
        /// the finding can select something.
        public let compositionID: UUID?
        public let severity: Severity
        /// `ConformanceKind`'s raw value, so the UI can group and the tests can
        /// assert on something stable.
        public let kind: String
        /// 1-based cue numbers, exactly as the operator sees them in AlphaSUB
        /// and as easyDCP numbers its spots.
        public let cueNumbers: [Int]
        public let title: String
        public let detail: String
        public let fix: String

        public init(sourceID: UUID, sourceName: String, compositionID: UUID?,
                    severity: Severity, kind: String, cueNumbers: [Int],
                    title: String, detail: String, fix: String) {
            self.sourceID = sourceID
            self.sourceName = sourceName
            self.compositionID = compositionID
            self.severity = severity
            self.kind = kind
            self.cueNumbers = cueNumbers
            self.title = title
            self.detail = detail
            self.fix = fix
        }
    }

    /// Which format spec a project's subtitles are held to.
    ///
    /// The package standard decides, not the file the cues arrived in: an SRT
    /// dropped into a SMPTE project will be written as ST 428-7 and has to
    /// meet ST 428-7's constraints. Judging it as an SRT — which has no spec
    /// at all here — is how the warning arrives after the DCP instead of
    /// before it.
    public static func formatID(for standard: DCPStandard) -> FormatID {
        standard == .interop ? .dcp_interop : .dcp_smpte
    }

    /// Every conformance problem across the project's subtitle sources.
    ///
    /// Pure and disk-free: it reads only the cues already in memory, so it is
    /// safe to run on every project change.
    ///
    /// `maxIssuesPerSource` caps the per-source output. A badly conformed
    /// 2,000-cue track can produce thousands of findings, and a strip showing
    /// "1,847 warnings" tells the operator less than one showing the first
    /// twenty and saying how many were left — see `truncated(_:)`.
    public static func check(project: DCPProject,
                             tracks: [UUID: Track],
                             maxIssuesPerSource: Int = 20) -> [Issue] {
        let format = formatID(for: project.standard)
        guard ConformanceValidator.spec(for: format) != nil else { return [] }

        var issues: [Issue] = []
        for source in project.subtitleSources {
            guard let track = tracks[source.id], !track.subtitles.isEmpty else { continue }

            // Timed against 01:00:00:00 (or 10:00:00:00) in a film that starts
            // at zero: said first, because every other finding about this
            // track is beside the point until its cues are where the film is.
            if let offset = SubtitleHourOffset.detect(source: source, track: track, in: project) {
                let first = offset.firstCue.smpteString
                issues.append(Issue(
                    sourceID: source.id,
                    sourceName: source.name,
                    compositionID: source.compositionID,
                    severity: .warning,
                    kind: "timebase_offset",
                    cueNumbers: [],
                    title: String(localized: "Subtitles are outside the film's time range"),
                    detail: String(localized: "“\(source.name)” starts at \(first): it is timed against \(offset.baseLabel), and the composition starts at 00:00:00:00. Its subtitles run past the end of the film."),
                    fix: String(localized: "Right-click the subtitle in the Assets and choose Rebase Timecode to 00:00:00:00.")))
            }

            // The cue timings are frame counts; comparing them to a frame
            // minimum needs the rate the DCP will actually run at. A track
            // imported at 25 fps into a 24 fps composition would otherwise be
            // measured against the wrong clock — and 15 frames is 0.6 s or
            // 0.625 s depending which one you believe.
            let rate = compositionRate(for: source, in: project)
                ?? track.subtitles.first?.startTime.frameRate
                ?? .fps24
            let conformed = track.subtitles.allSatisfy { $0.startTime.frameRate == rate }
                ? track
                : retimed(track, to: rate)

            // Subtitles drawn over each other: the picture they are drawn on
            // is the composition's. A track still placed and worded as its
            // package wrote it is judged where the FILE puts each line —
            // the export's own judgement re-places every line, and on a
            // package nobody touched that is a question nobody asked. Any
            // other track is judged as it will be written. Never both.
            let picture = pictureSize(for: source, in: project)
            var found = ConformanceValidator.validatePerCue(
                [conformed], formatID: format, options: nil, expectedFrameRate: rate,
                pictureSize: picture)
            var notes: [ConformanceIssue] = []
            if track.isAsImportedFromDCP {
                // The rest of `validatePerCue` (spot length, gap, line length)
                // still applies; only its export placement is replaced.
                found.removeAll { $0.kind == .overlapOnScreen }
                // No font in memory here (this pass reads no disk): the check
                // estimates the package's, and stays silent when unsure.
                let inFile = ConformanceValidator.onScreenOverlaps(inFile: conformed, pictureSize: picture)
                found += inFile.filter { !$0.kind.isInformation }
                notes = inFile.filter { $0.kind.isInformation }
            }

            func issue(_ issue: ConformanceIssue) -> Issue {
                Issue(sourceID: source.id,
                      sourceName: source.name,
                      compositionID: source.compositionID,
                      severity: issue.kind.isInformation ? .information
                          : (issue.severity == .error ? .error : .warning),
                      kind: issue.kind.rawValue,
                      cueNumbers: issue.cueNumbers,
                      title: issue.title,
                      detail: issue.detail,
                      fix: issue.fix)
            }
            issues += found.prefix(maxIssuesPerSource).map(issue)
            // Information is never cut by the cap: it says what was not looked at.
            issues += notes.map(issue)
            if found.count > maxIssuesPerSource {
                issues.append(truncated(source: source,
                                        shown: maxIssuesPerSource,
                                        total: found.count))
            }
        }
        return issues
    }

    /// The picture the source's subtitles are drawn on: the stored raster of
    /// the composition it belongs to, as its CPL will state it. Nil (Flat)
    /// when the source is not bound to one or nothing states a raster.
    private static func pictureSize(for source: DCPSubtitleSource,
                                    in project: DCPProject) -> CGSize? {
        guard let uuid = compositionID(for: source),
              let composition = project.compositions.first(where: { $0.uuid == uuid }),
              let stored = DCPExportPlanner.resolvedPictureAreas(
                  metadata: project.cplMetadata(for: uuid), composition: composition).stored
        else { return nil }
        return CGSize(width: stored.width, height: stored.height)
    }

    private static func compositionID(for source: DCPSubtitleSource) -> UUID? {
        switch source.binding {
        case .reelLocal(let compositionID, _): return compositionID
        case .compositionTime: return source.compositionID
        }
    }

    /// The edit rate the source will be written at, from the composition it
    /// belongs to. Nil when the source is not bound to one yet.
    private static func compositionRate(for source: DCPSubtitleSource,
                                        in project: DCPProject) -> FrameRate? {
        guard let uuid = compositionID(for: source),
              let composition = project.compositions.first(where: { $0.uuid == uuid })
        else { return nil }
        return DCPExportPlanner.frameRate(editRateNum: composition.editRateNum,
                                          editRateDen: composition.editRateDen)
    }

    /// Re-express the cues at another rate so the frame arithmetic is done in
    /// the clock the package runs at. Wall-clock times are preserved — this
    /// changes how the timings are counted, never when they happen.
    private static func retimed(_ track: Track, to rate: FrameRate) -> Track {
        var copy = track
        copy.frameRate = rate
        copy.subtitles = track.subtitles.map { cue in
            var moved = cue
            moved.startTime = cue.startTime.converted(to: rate)
            moved.endTime = cue.endTime.converted(to: rate)
            return moved
        }
        return copy
    }

    private static func truncated(source: DCPSubtitleSource,
                                  shown: Int, total: Int) -> Issue {
        Issue(sourceID: source.id,
              sourceName: source.name,
              compositionID: source.compositionID,
              severity: .warning,
              kind: "truncated",
              cueNumbers: [],
              title: String(localized: "\(total - shown) more issues in this track"),
              detail: String(localized: "Only the first \(shown) conformance issues in “\(source.name)” are listed."),
              fix: String(localized: "Open the track in AlphaSUB to see and fix them all."))
    }
}
