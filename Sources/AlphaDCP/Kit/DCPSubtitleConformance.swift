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

            let found = ConformanceValidator.validatePerCue(
                [conformed], formatID: format, options: nil, expectedFrameRate: rate)

            for issue in found.prefix(maxIssuesPerSource) {
                issues.append(Issue(
                    sourceID: source.id,
                    sourceName: source.name,
                    compositionID: source.compositionID,
                    severity: issue.severity == .error ? .error : .warning,
                    kind: issue.kind.rawValue,
                    cueNumbers: issue.cueNumbers,
                    title: issue.title,
                    detail: issue.detail,
                    fix: issue.fix))
            }
            if found.count > maxIssuesPerSource {
                issues.append(truncated(source: source,
                                        shown: maxIssuesPerSource,
                                        total: found.count))
            }
        }
        return issues
    }

    /// The edit rate the source will be written at, from the composition it
    /// belongs to. Nil when the source is not bound to one yet.
    private static func compositionRate(for source: DCPSubtitleSource,
                                        in project: DCPProject) -> FrameRate? {
        let uuid: UUID?
        switch source.binding {
        case .reelLocal(let compositionID, _): uuid = compositionID
        case .compositionTime: uuid = source.compositionID
        }
        guard let uuid,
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
