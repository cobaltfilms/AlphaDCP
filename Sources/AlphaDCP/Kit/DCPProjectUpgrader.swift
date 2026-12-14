import Foundation

// MARK: - Upgrading a project written by an earlier AlphaDCP
//
// Every `.alphadcp` states the format it was written in
// (`DCPProject.formatVersion`). Opening an older one runs each step from its
// version up to `DCPProject.currentFormatVersion`, in order, and every step
// says what it changed. Those notes are shown to the operator, because an
// upgrade that rewrites a project silently is how a mix goes missing.
//
// Steps work on the decoded project: every format so far only ADDED optional
// fields, so older JSON still decodes into today's model. A future change that
// renames or removes a field needs a step on the raw JSON before decoding —
// add that layer here when it is first needed, not before.
//
// Adding a step means bumping `currentFormatVersion` with it. The bump is also
// what makes an older AlphaDCP refuse the file ("saved by a newer version")
// instead of opening it and silently dropping what it cannot read, which is
// what AlphaDCP 1.0.15 does to a 1.2.0 project: that format number never moved.
//
// Not to be confused with `DCPProjectMigrator`, which turns a legacy AlphaSUB
// `.alphasub` into an AlphaDCP project.

public enum DCPProjectUpgrader {

    /// One format change. `apply` takes a project at `from` to `from + 1` and
    /// returns what it changed, in words an operator can act on.
    public struct Step: Sendable {
        public let from: Int
        public let summary: String
        let apply: @Sendable (inout DCPProject) -> [String]
    }

    /// In order, one per format version.
    public static let steps: [Step] = [
        Step(from: 1,
             summary: "Sound routed straight from WAV files becomes a sound source in Assets",
             apply: soundRoutingBecomesSource),
    ]

    public struct Outcome: Sendable {
        public var project: DCPProject
        /// What the upgrade changed, for the Migration notes panel.
        public var notes: [String]
        /// The format the project was written in, or nil when it was current.
        public var upgradedFrom: Int?
    }

    public static func upgrade(_ project: DCPProject) -> Outcome {
        let original = project.formatVersion
        guard original < DCPProject.currentFormatVersion else {
            return Outcome(project: project, notes: [], upgradedFrom: nil)
        }
        var upgraded = project
        var notes: [String] = []
        for step in steps where step.from >= original && step.from < DCPProject.currentFormatVersion {
            notes += step.apply(&upgraded)
            upgraded.formatVersion = step.from + 1
        }
        upgraded.formatVersion = DCPProject.currentFormatVersion
        return Outcome(project: upgraded, notes: notes, upgradedFrom: original)
    }

    // MARK: 1 → 2 (AlphaDCP 1.2.1)

    /// Up to 1.0.15, WAV files routed in Import Audio were written into the
    /// package sound at export. Since 1.2.0 sound is a source the operator
    /// places on reels, and the export never writes a routing's files, so a
    /// 1.0 project that relied on it exported without its sound and said
    /// nothing. This step does what Import Audio does now: the files become a
    /// source in Assets, and the routing keeps only the layout, which is what
    /// the CPL's MainSoundConfiguration states. It does NOT place the source:
    /// which reels a mix belongs on is the operator's call (Paul, 2026-09-10).
    static func soundRoutingBecomesSource(_ project: inout DCPProject) -> [String] {
        guard var routing = project.audioRouting, routing.hasAssignedSources else { return [] }
        guard let source = DCPSoundSource(routing: routing) else {
            return [String(localized: "This project routed WAV files straight into the package sound, and their length could not be read. Re-import them with Import Audio and place the sound on its reels — until then the export writes no sound from them.")]
        }
        project.soundSources = (project.soundSources ?? []) + [source]
        routing.assignments = [:]
        project.audioRouting = routing
        let name = source.name
        return [String(localized: "This project routed WAV files straight into the package sound, which AlphaDCP no longer does at export. “\(name)” is now in Assets: place it on the reels it belongs to before exporting.")]
    }
}
