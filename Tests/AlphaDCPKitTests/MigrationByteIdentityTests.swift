import XCTest
import AlphaSubCore
import AlphaSubFormats
import AlphaSubDCPNaming
import AlphaSubDCPRead
@testable import AlphaDCPKit

/// **The gate.** Nothing that builds on the typed subtitle style may land
/// until this passes.
///
/// A legacy `.alphasub` project carries its DCP subtitle appearance as ~11
/// stringly-typed `Track.metadata` entries. `DCPProjectMigrator` lifts those
/// into a typed `DCPSubtitleStyle`, and `DCPSubtitleStyle.apply(to:)` projects
/// them back onto a `Track` right before it reaches the *unchanged* exporters.
///
/// The exporters emit those values **verbatim**. So the only meaningful
/// definition of "the migration is correct" is: exporting the migrated project
/// produces the same bytes as exporting the original. Not "equivalent XML", not
/// "ClairMeta still passes" — the same bytes. A package that differs but still
/// validates is precisely the failure that reaches a film lab instead of CI.
///
/// ── Why the exports must be pinned first ────────────────────────────────────
///
/// Three values in a DCP subtitle export are nondeterministic *by design*, and
/// a byte comparison that ignores them fails on noise rather than on
/// regression — at which point whoever hits it deletes the test:
///
///   1. `dcp_resource_id` — defaults to a fresh `UUID()` per export
///      (`DCPSMPTEFormat.swift:479`, `DCPInterOpFormat.swift:432`).
///   2. `dcp_font_urn` — when absent *and* font data is bundled, a fresh
///      `UUID()` is generated into `ExportOptions.extra`
///      (`SubtitleDocumentViewModel+Notifications.swift:148`).
///   3. `<IssueDate>` — a live timestamp (`DCPIssueDate.string()`, called from
///      `DCPSMPTEFormat.swift`).
///
/// (1) and (2) are pinned through `ExportOptions.extra`. (3) cannot be — there
/// is no option for it — so it is normalised out of both sides, and a test
/// below proves the normaliser actually does something, so it cannot rot into a
/// no-op that silently hides a real diff.
final class MigrationByteIdentityTests: XCTestCase {

    // MARK: Pinning

    private static let pinnedResourceID = "11111111-2222-3333-4444-555555555555"
    private static let pinnedFontURN = "urn:uuid:d86e5ebf-8697-4f0d-b44f-b78a64437d36"

    private func pinnedOptions() -> ExportOptions {
        var opts = ExportOptions()
        opts.extra["dcp_resource_id"] = Self.pinnedResourceID
        opts.extra["dcp_font_urn"] = Self.pinnedFontURN
        return opts
    }

    /// Replace the live timestamp so two exports taken milliseconds apart are
    /// comparable. Everything else is compared byte-for-byte.
    private func normalisingIssueDate(_ data: Data) -> String {
        let text = String(decoding: data, as: UTF8.self)
        guard let open = text.range(of: "<IssueDate>"),
              let close = text.range(of: "</IssueDate>") else { return text }
        return text.replacingCharacters(in: open.upperBound..<close.lowerBound, with: "PINNED")
    }

    // MARK: Fixture — deliberately hostile values
    //
    // Every one of these is a spelling the adapter could plausibly "tidy up":
    // the exporter's bare `1.5` rather than the sheet's `1.50`, a lowercase
    // 6-digit colour, a family name in `dcp_font_id` (which the importers use
    // for the XML's symbolic id instead).

    private func legacyTrack(id: UUID = UUID()) -> Track {
        var track = Track(id: id, name: "FR", language: "fr")
        track.subtitles = [
            Subtitle(startTime: Timecode(h: 0, m: 0, s: 1, f: 0, frameRate: .fps24),
                     endTime: Timecode(h: 0, m: 0, s: 3, f: 12, frameRate: .fps24),
                     textBlocks: [TextBlock(plainText: "Première ligne")]),
            Subtitle(startTime: Timecode(h: 0, m: 0, s: 5, f: 0, frameRate: .fps24),
                     endTime: Timecode(h: 0, m: 0, s: 7, f: 0, frameRate: .fps24),
                     textBlocks: [TextBlock(plainText: "Deuxième ligne")]),
        ]
        track.metadata = [
            "dcp_font_id": "Arial",
            "dcp_font_uri": "Arial.ttf",
            "dcp_font_color": "ffabcdef",       // lowercase, must NOT be uppercased
            "dcp_font_size": "42",              // absent would emit 40
            "dcp_font_weight": "bold",
            "dcp_font_effect": "border",
            "dcp_font_effectColor": "FF102030",
            "dcp_font_effectSize": "1.5",       // sheet writes 1.50; must NOT be reformatted
            "dcp_font_aspect": "1.00",
            "dcp_line_height": "1.20",
            "dcp_language_raw": "fr-FR",
            // Reel binding — consumed by the migrator, must not reach the XML.
            "dcp_reel_local": "1",
            "dcp_reel_index": "0",
        ]
        return track
    }

    private func legacyDocument(track: Track,
                                composition: DCPComposition) -> SubtitleDocument {
        let data = try! JSONEncoder().encode([composition])
        return SubtitleDocument(
            tracks: [track],
            featureMetadata: [DCPProjectMigrator.LegacyFeatureKey.compositionSet: data])
    }

    private func composition(subtitleFrom trackID: UUID) -> DCPComposition {
        var reel = DCPReel(uuid: UUID())
        reel.picture = DCPAssetRef(kind: .picture, editRateNum: 24,
                                   intrinsicDuration: 1000, duration: 1000)
        reel.subtitle = .projectSubtitle(trackID: trackID, editRateNum: 24, duration: 1000)
        return DCPComposition(uuid: UUID(), standard: .smpte, title: "MyFilm", reels: [reel])
    }

    /// Run a track through migration and back out the other side, exactly as
    /// the app will: migrate → look up the source → re-apply its style.
    private func migratedTrack(from document: SubtitleDocument,
                               trackID: UUID) throws -> Track {
        let result = DCPProjectMigrator.migrate(document, title: "MyFilm")
        let source = try XCTUnwrap(result.project.subtitleSource(trackID),
                                   "the migrated source must keep the original Track id")
        let base = try XCTUnwrap(result.tracks[trackID])
        return source.style.applied(to: base)
    }

    // MARK: The gate itself

    func testSMPTEExportIsByteIdenticalAfterMigration() throws {
        let track = legacyTrack()
        let document = legacyDocument(track: track, composition: composition(subtitleFrom: track.id))

        let before = try DCPSMPTEExporter.export([track], options: pinnedOptions())
        let after = try DCPSMPTEExporter.export([migratedTrack(from: document, trackID: track.id)],
                                               options: pinnedOptions())

        XCTAssertEqual(normalisingIssueDate(after), normalisingIssueDate(before),
                       "migration changed the emitted SMPTE subtitle XML")
    }

    func testInterOpExportIsByteIdenticalAfterMigration() throws {
        let track = legacyTrack()
        let document = legacyDocument(track: track, composition: composition(subtitleFrom: track.id))

        let before = try DCPInterOpExporter.export([track], options: pinnedOptions())
        let after = try DCPInterOpExporter.export([migratedTrack(from: document, trackID: track.id)],
                                                  options: pinnedOptions())

        XCTAssertEqual(normalisingIssueDate(after), normalisingIssueDate(before),
                       "migration changed the emitted InterOp subtitle XML")
    }

    /// InterOp drops the effect attributes entirely unless `borderWidth > 0`
    /// (`DCPInterOpFormat.swift:389-396`), so the effect keys take a different
    /// code path here. Exercise it rather than assuming the default covers it.
    func testInterOpWithBorderWidthIsAlsoByteIdentical() throws {
        let track = legacyTrack()
        let document = legacyDocument(track: track, composition: composition(subtitleFrom: track.id))

        var opts = pinnedOptions()
        opts.borderWidth = 2
        opts.borderColor = "102030"

        let before = try DCPInterOpExporter.export([track], options: opts)
        let after = try DCPInterOpExporter.export([migratedTrack(from: document, trackID: track.id)],
                                                  options: opts)

        XCTAssertEqual(normalisingIssueDate(after), normalisingIssueDate(before))
    }

    // MARK: The gate must be capable of failing

    /// A comparison that cannot fail is worse than none, because it reads as
    /// proof. Perturb one byte of one metadata value and require a diff.
    func testGateDetectsASingleReformattedValue() throws {
        let track = legacyTrack()
        let document = legacyDocument(track: track, composition: composition(subtitleFrom: track.id))

        var tampered = try migratedTrack(from: document, trackID: track.id)
        tampered.metadata["dcp_font_effectSize"] = "1.50"   // the plausible "tidy-up"

        let before = try DCPSMPTEExporter.export([track], options: pinnedOptions())
        let after = try DCPSMPTEExporter.export([tampered], options: pinnedOptions())

        XCTAssertNotEqual(normalisingIssueDate(after), normalisingIssueDate(before),
                          "1.5 → 1.50 must be detected; if not, the gate is asleep")
    }

    /// Likewise for the colour case-fold, which is the other tempting cleanup.
    func testGateDetectsAnUppercasedColour() throws {
        let track = legacyTrack()
        let document = legacyDocument(track: track, composition: composition(subtitleFrom: track.id))

        var tampered = try migratedTrack(from: document, trackID: track.id)
        tampered.metadata["dcp_font_color"] = "FFABCDEF"

        let before = try DCPSMPTEExporter.export([track], options: pinnedOptions())
        let after = try DCPSMPTEExporter.export([tampered], options: pinnedOptions())

        XCTAssertNotEqual(normalisingIssueDate(after), normalisingIssueDate(before))
    }

    /// The dropped-key case, which is what the original "write only non-default
    /// values" design would have produced for `dcp_font_size`.
    func testGateDetectsADroppedKey() throws {
        let track = legacyTrack()
        let document = legacyDocument(track: track, composition: composition(subtitleFrom: track.id))

        var tampered = try migratedTrack(from: document, trackID: track.id)
        tampered.metadata.removeValue(forKey: "dcp_font_size")   // absent → exporter emits 40

        let before = try DCPSMPTEExporter.export([track], options: pinnedOptions())
        let after = try DCPSMPTEExporter.export([tampered], options: pinnedOptions())

        XCTAssertNotEqual(normalisingIssueDate(after), normalisingIssueDate(before),
                          "omitting dcp_font_size changes Size=42 to Size=40")
    }

    /// The IssueDate normaliser must actually normalise. If it silently became a
    /// no-op, every comparison above would still pass while comparing timestamps.
    func testIssueDateNormaliserIsNotANoOp() throws {
        let track = legacyTrack()
        let raw = try DCPSMPTEExporter.export([track], options: pinnedOptions())
        let text = String(decoding: raw, as: UTF8.self)

        XCTAssertTrue(text.contains("<IssueDate>"), "fixture should exercise IssueDate")
        XCTAssertTrue(normalisingIssueDate(raw).contains("<IssueDate>PINNED</IssueDate>"))
        XCTAssertNotEqual(normalisingIssueDate(raw), text)
    }

    /// And the pinning must be doing work too: without it, two identical
    /// exports differ, because the resource id is regenerated each time.
    func testUnpinnedExportsAreNondeterministic() throws {
        let track = legacyTrack()
        let a = try DCPSMPTEExporter.export([track], options: ExportOptions())
        let b = try DCPSMPTEExporter.export([track], options: ExportOptions())

        XCTAssertNotEqual(normalisingIssueDate(a), normalisingIssueDate(b),
                          "dcp_resource_id should be a fresh UUID per export — "
                          + "if this ever passes, the pinning above is unnecessary "
                          + "and the comment explaining it is wrong")
    }

    // MARK: Binding keys must not leak into the XML

    /// The reel binding moves into `DCPSubtitleSource.Binding`. If those keys
    /// also survived on the Track they would be a second source of truth — and
    /// `apply(to:)` deliberately clears keys it does not own.
    func testReelBindingKeysDoNotSurviveOntoTheExportedTrack() throws {
        let track = legacyTrack()
        let document = legacyDocument(track: track, composition: composition(subtitleFrom: track.id))
        let migrated = try migratedTrack(from: document, trackID: track.id)

        for key in DCPProjectMigrator.LegacyKey.all {
            XCTAssertNil(migrated.metadata[key], "\(key) should have been consumed into Binding")
        }
    }

    /// …and the binding itself must have been recovered, not just discarded.
    func testBindingWasActuallyRecovered() throws {
        let track = legacyTrack()
        let comp = composition(subtitleFrom: track.id)
        let document = legacyDocument(track: track, composition: comp)

        let result = DCPProjectMigrator.migrate(document, title: "MyFilm")
        XCTAssertEqual(result.project.subtitleSources.first?.binding,
                       .reelLocal(compositionID: comp.uuid, reelIndex: 0))
        XCTAssertTrue(result.warnings.isEmpty, "got \(result.warnings)")
    }
}
