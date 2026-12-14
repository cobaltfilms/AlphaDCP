import Foundation
import AlphaSubDCPNaming

// MARK: - RDD 52 (Bv2.1) marker conformance
//
// The first slice of the native Bv2.1 validator. Marker rules are implemented
// first because they are fully enumerable from the standard and need no package
// on disk — which makes them testable, and makes the "is this Bv2.1?" toolbar
// chip meaningful before the rest of the engine exists.
//
// The governing design decision: RDD 52 constrains only FOUR marker facts. The
// rest of the ST 429-7 registry is legal but unconstrained. So this enforces
// exactly what the standard says and nothing more — a validator that flagged a
// package for omitting FFTC would reject perfectly conformant DCPs, which is
// worse than not validating at all because it trains people to ignore it.
//
// Note ClairMeta checks NONE of this (no ContentKind checks exist in it at all,
// and markers are parsed but never validated), so this is genuinely additive
// rather than a reimplementation.

public enum Bv21MarkerRules {

    public enum Severity: String, Codable, Sendable, Equatable {
        /// RDD 52 says "shall" — the package is non-conformant.
        case error
        /// RDD 52 says "should" — conformant, but flagged.
        case warning
    }

    public struct Finding: Sendable, Equatable {
        public let severity: Severity
        /// The RDD 52 clause, so a user can look it up rather than trust us.
        public let clause: String
        public let message: String
        public let compositionID: UUID?
        public let reelIndex: Int?

        public init(severity: Severity, clause: String, message: String,
                    compositionID: UUID? = nil, reelIndex: Int? = nil) {
            self.severity = severity
            self.clause = clause
            self.message = message
            self.compositionID = compositionID
            self.reelIndex = reelIndex
        }
    }

    /// Everything the rules need, decoupled from the document model so this
    /// stays testable and can also run against an *imported* third-party
    /// package that was never a `DCPProject`.
    public struct CompositionInput: Sendable, Equatable {
        public let compositionID: UUID
        /// ST 429-7 ContentKind, lowercase.
        public let contentKind: String
        /// Per-reel duration in edit units, in reel order.
        public let reelDurations: [Int]
        /// Marker sets present, keyed by reel index.
        public let markerSets: [Int: [DCPMarker]]

        /// Whether this package actually claims Bv2.1.
        ///
        /// RDD 52 is a constraint profile, not the spec. Its clauses have no
        /// standing over an InterOp or plain SMPTE 429 package, and reporting
        /// them anyway is worse than reporting nothing: it fills the findings
        /// strip with violations of a specification the package was never
        /// built to, and trains the user to ignore it. InterOp has no marker
        /// asset at all, so "FFOC should be present" is advice that cannot
        /// even be followed.
        ///
        /// Defaults to true so existing call sites keep their behaviour; the
        /// app passes `project.profile.enforcesBv21`.
        public let enforcesBv21: Bool

        public init(compositionID: UUID,
                    contentKind: String,
                    reelDurations: [Int],
                    markerSets: [Int: [DCPMarker]],
                    enforcesBv21: Bool = true) {
            self.compositionID = compositionID
            self.contentKind = contentKind
            self.reelDurations = reelDurations
            self.markerSets = markerSets
            self.enforcesBv21 = enforcesBv21
        }

        /// Every marker in the composition, with the reel it sits on.
        var allMarkers: [(reel: Int, marker: DCPMarker)] {
            markerSets
                .sorted { $0.key < $1.key }
                .flatMap { entry in entry.value.map { (reel: entry.key, marker: $0) } }
        }

        func contains(_ label: DCPMarkerLabel) -> Bool {
            allMarkers.contains { $0.marker.label == label }
        }
    }

    /// Apply the RDD 52 marker clauses.
    public static func validate(_ input: CompositionInput) -> [Finding] {
        // A package that does not claim Bv2.1 is not measured against it.
        // Structural checks below (a marker on a reel that does not exist, an
        // offset past the end of its reel) would still be meaningful, but a
        // non-Bv2.1 package authored here has no markers at all, so there is
        // nothing for them to catch.
        guard input.enforcesBv21 else { return [] }

        var findings: [Finding] = []

        // §8.5 — ContentKind "feature" shall carry FFEC and FFMC.
        //
        // Comparison is case-insensitive on our side even though ST 429-7 values
        // are lowercase, because third-party CPLs in the wild are not reliably
        // so, and refusing to recognise "Feature" would produce a false pass on
        // the rule that matters most.
        if input.contentKind.lowercased() == "feature" {
            for label in DCPMarkerLabel.requiredForFeature where !input.contains(label) {
                // The label and its name are data (ST 429-7), so they travel
                // as arguments; the sentence around them is the key.
                let labelCode = label.rawValue
                let name = label.displayName
                findings.append(Finding(
                    severity: .error,
                    clause: "RDD 52 §8.5",
                    message: String(localized: "ContentKind is \"feature\", so \(labelCode) (\(name)) must be present."),
                    compositionID: input.compositionID))
            }
        }

        // §8.5 — FFOC should be present and equal to 1.
        if let ffoc = input.allMarkers.first(where: { $0.marker.label == .ffoc }) {
            if ffoc.marker.offsetEditUnits != 1 {
                // Numbers go in as text: an Int in a localized string is
                // formatted for the locale ("48 000"), and a frame offset is
                // not a quantity to be grouped.
                let found = "\(ffoc.marker.offsetEditUnits)"
                findings.append(Finding(
                    severity: .warning,
                    clause: "RDD 52 §8.5",
                    message: String(localized: "FFOC should be 1; found \(found)."),
                    compositionID: input.compositionID,
                    reelIndex: ffoc.reel))
            }
        } else {
            findings.append(Finding(
                severity: .warning,
                clause: "RDD 52 §8.5",
                message: String(localized: "FFOC (First Frame of Composition) should be present on every CPL."),
                compositionID: input.compositionID))
        }

        // §8.5 — LFOC should be present and equal to (last reel Duration) − 1.
        let expectedLFOC = (input.reelDurations.last ?? 0) - 1
        if let lfoc = input.allMarkers.first(where: { $0.marker.label == .lfoc }) {
            if expectedLFOC >= 0, lfoc.marker.offsetEditUnits != expectedLFOC {
                let expectedText = "\(expectedLFOC)"
                let found = "\(lfoc.marker.offsetEditUnits)"
                findings.append(Finding(
                    severity: .warning,
                    clause: "RDD 52 §8.5",
                    message: String(localized: "LFOC should be \(expectedText) (last reel duration − 1); found \(found)."),
                    compositionID: input.compositionID,
                    reelIndex: lfoc.reel))
            }
        } else {
            findings.append(Finding(
                severity: .warning,
                clause: "RDD 52 §8.5",
                message: String(localized: "LFOC (Last Frame of Composition) should be present on every CPL."),
                compositionID: input.compositionID))
        }

        // Structural sanity, not RDD 52: a marker cannot sit beyond its reel.
        // Reported as an error because such a CPL is malformed regardless of
        // profile — but clause-labelled honestly so it is not mistaken for a
        // Bv2.1 requirement.
        for (reel, marker) in input.allMarkers {
            let labelCode = marker.label.rawValue
            let reelNumber = "\(reel + 1)"
            guard reel >= 0, reel < input.reelDurations.count else {
                findings.append(Finding(
                    severity: .error,
                    clause: "structural",
                    message: String(localized: "\(labelCode) references reel \(reelNumber), which does not exist."),
                    compositionID: input.compositionID,
                    reelIndex: reel))
                continue
            }
            let duration = input.reelDurations[reel]
            if marker.offsetEditUnits < 0 || marker.offsetEditUnits >= duration {
                let position = "\(marker.offsetEditUnits)"
                let lastFrame = "\(max(0, duration - 1))"
                findings.append(Finding(
                    severity: .error,
                    clause: "structural",
                    message: String(localized: "\(labelCode) offset \(position) is outside reel \(reelNumber) (0…\(lastFrame))."),
                    compositionID: input.compositionID,
                    reelIndex: reel))
            }
        }

        return findings
    }

    /// Placeholder markers to insert when the user sets ContentKind to
    /// "feature", so the UI can show them in an unplaced state rather than
    /// silently emitting a non-conformant package.
    ///
    /// RDD 52's informative note is explicit that FFEC and FFMC **may share a
    /// frame** when only one kind of credit exists, so seeding both at the same
    /// offset is a legitimate starting point rather than a placeholder hack.
    public static func placeholdersForFeature(existing: [DCPMarker],
                                              atOffset offset: Int) -> [DCPMarker] {
        DCPMarkerLabel.requiredForFeature
            .filter { label in !existing.contains { $0.label == label } }
            .map { DCPMarker(label: $0, offsetEditUnits: offset) }
    }
}
