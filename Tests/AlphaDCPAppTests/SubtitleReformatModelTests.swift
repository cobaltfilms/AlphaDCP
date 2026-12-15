import XCTest
import SwiftUI
import AppKit
import AlphaSubCore
import AlphaSubDCPNaming
import AlphaSubDCPRead
import AlphaSubDCPWrite
import AlphaSubFormats
import AlphaDCPKit
@testable import AlphaDCPApp

/// The model's half of the Reformat tab: which subtitle it is about, and the
/// one mutation. The rules of a reformat are Kit's and are tested there; what
/// is pinned here is everything around the act — that a reformat which changes
/// nothing leaves no trace, that one undo puts back the cues AND the reel,
/// that a subtitle which must be left alone is, and that a file is never taken
/// off the package's own carriage for nothing.
///
/// Every project here is a real import: a package written by the writer and
/// opened through `AlphaDCPModel.importDCP`, so the reel slots, bindings and
/// track defaults are the ones the app actually produces.
@MainActor
final class SubtitleReformatModelTests: XCTestCase {

    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("alphadcp-reformat-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: Fixtures

    private func cue(_ text: String, from start: Double, to end: Double) -> Subtitle {
        Subtitle(startTime: Timecode.fromSeconds(start, frameRate: .fps24),
                 endTime: Timecode.fromSeconds(end, frameRate: .fps24),
                 textBlocks: text.split(separator: "\n").map { TextBlock(plainText: String($0)) },
                 isAI: false)
    }

    private func cueTrack() -> Track {
        var track = Track(name: "FR", language: LanguageCode("fr"))
        track.frameRate = .fps24
        // The first cue is on screen at 00:00:00:00, where a transport with
        // nothing loaded sits.
        track.subtitles = [cue("Bonjour", from: 0, to: 2),
                           cue("Deux lignes\nici", from: 3, to: 5)]
        return track
    }

    /// A subtitle-only package of `reels` reels, written by the writer.
    private func writePackage(reels: Int, standard: DCPStandard = .smpte) throws -> URL {
        let name = "Film_SHR_F_FR-FR_51_2K_OV"
        let font = try? Data(contentsOf: URL(fileURLWithPath: "/System/Library/Fonts/Supplemental/Arial.ttf"))
        let request = DCPPackageWriter.Request(
            packageName: name, contentKind: "short", standard: standard,
            versions: [.init(cplName: name, reels: (0..<reels).map { _ in
                DCPPackageWriter.ReelSubtitles(track: cueTrack())
            })],
            fontData: font,
            frameRate: .fps24)
        return try DCPPackageWriter.write(
            request, into: root.appendingPathComponent("in-\(UUID().uuidString)")).packageURL
    }

    /// That package opened as a project. One reel leaves the reel shipping
    /// the package's own file; several make the reader point each reel at its
    /// parsed track.
    private func importedModel(reels: Int, standard: DCPStandard = .smpte) throws -> AlphaDCPModel {
        try importedModel(try writePackage(reels: reels, standard: standard))
    }

    private func importedModel(_ package: URL) throws -> AlphaDCPModel {
        let model = AlphaDCPModel()
        XCTAssertTrue(model.importDCP(at: package))
        XCTAssertFalse(model.isDirty, "an import is not an edit")
        // Whatever the import had to say is not what these tests read.
        model.dismissMessage()
        return model
    }

    /// The sources in reel order.
    private func sourcesInReelOrder(_ store: DCPProjectStore) throws -> [UUID] {
        let ids = store.project.compositions[0].reels.compactMap { $0.subtitle?.sourceTrackID }
        return ids.isEmpty ? [try XCTUnwrap(store.project.subtitleSources.first?.id)] : ids
    }

    /// Something every fixture track has to change: a size no package states.
    private var restyle: SubtitleReformat {
        var reformat = SubtitleReformat()
        reformat.fontSize = 37
        reformat.verticalPosition = 12
        return reformat
    }

    /// A reformat ticked with exactly what the subtitles already have.
    private func whatItAlreadyHas(_ store: DCPProjectStore, _ ids: [UUID]) throws -> SubtitleReformat {
        let tracks = ids.compactMap { store.exportTrack(for: $0) }
        let survey = SubtitleReformat.survey(of: tracks)
        var reformat = SubtitleReformat()
        reformat.verticalPosition = try XCTUnwrap(survey.bandPosition)
        if case .stated(let size) = survey.size { reformat.fontSize = Int(size) }
        XCTAssertFalse(reformat.isEmpty)
        XCTAssertTrue(reformat.impact(on: tracks).changesNothing, "the fixture's premise")
        return reformat
    }

    private func size(_ store: DCPProjectStore, _ id: UUID) -> String? {
        store.exportTrack(for: id)?.metadata[DCPSubtitleStyle.Key.size]
    }

    private func band(_ store: DCPProjectStore, _ id: UUID) -> Double? {
        store.exportTrack(for: id).flatMap { SubtitleReformat.survey(of: [$0]).bandPosition }
    }

    /// What the confirmation dialog keeps when its button is pressed: the
    /// plan it words its question from.
    private func question(_ model: AlphaDCPModel, _ reformat: SubtitleReformat,
                          _ ids: [UUID]) throws -> SubtitleReformatConfirmation {
        try XCTUnwrap(model.reformatConfirmation(for: model.reformatPlan(reformat, sourceIDs: ids)))
    }

    private let changedMeanwhile =
        "The project changed while the question was on screen. Nothing was reformatted."

    /// The package an export of the project would write, as `exportPackage`
    /// plans it, for the standard picked in the Export window.
    private func exportPlan(_ store: DCPProjectStore, as standard: DCPStandard) throws -> DCPExportPlanner.Plan {
        var project = store.project
        project.standard = standard
        switch DCPExportPlanner.plan(project: project, tracks: store.allTracks(), packageName: "Out") {
        case .success(let plan): return plan
        case .failure(let error): throw error
        }
    }

    /// The `Size` and vertical position attributes an exporter writes for a
    /// track — the writer hands the planned track to these same exporters.
    /// The two dialects spell the position differently (`Vposition` /
    /// `VPosition`), so names are matched without case.
    private func written(_ track: Track, as standard: DCPStandard) throws -> (sizes: Set<String>, vpositions: Set<Double>) {
        let data = standard == .smpte ? try DCPSMPTEExporter.export([track])
                                      : try DCPInterOpExporter.export([track])
        let xml = String(decoding: data, as: UTF8.self)
        func values(of name: String, in element: String) -> [String] {
            xml.components(separatedBy: "<\(element) ").dropFirst().compactMap { rest -> String? in
                // The leading space makes " size=" the attribute's whole
                // name, wherever it stands in the element.
                let attributes = " " + rest.prefix(while: { $0 != ">" }).lowercased()
                guard let start = attributes.range(of: " \(name)=\"") else { return nil }
                return String(attributes[start.upperBound...].prefix(while: { $0 != "\"" }))
            }
        }
        return (Set(values(of: "size", in: "Font")),
                Set(values(of: "vposition", in: "Text").compactMap(Double.init)))
    }

    // MARK: A reformat that changes nothing

    /// Ticking a row with the value the subtitle already has is not an edit.
    /// `snapshotForUndo` clears the redo stack and `markDirty` is
    /// unconditional, so "nothing changed" has to be known before either: no
    /// undo step, no "— Edited", no banner, and the redo the operator had is
    /// still there.
    func testAReformatThatChangesNothingLeavesNoUndoStepAndNoEdit() throws {
        let model = try importedModel(reels: 3)
        let store = try XCTUnwrap(model.store)
        let ids = try sourcesInReelOrder(store)
        let reformat = try whatItAlreadyHas(store, ids)
        model.subtitleReformatDraft.reformat = reformat
        let revision = store.contentRevision

        XCTAssertNil(model.reformatSubtitles(reformat, sourceIDs: ids))

        XCTAssertFalse(store.canUndo)
        XCTAssertFalse(model.isDirty)
        XCTAssertNil(model.message)
        XCTAssertEqual(store.contentRevision, revision, "no track was written back")
        XCTAssertEqual(model.subtitleReformatDraft.reformat, reformat,
                       "the ticks are only cleared by a reformat that happened")
        XCTAssertNil(model.subtitleReformatDraft.lastOutcome)
    }

    /// The same, with a redo waiting: a no-op must not cost the operator the
    /// step they had just undone.
    func testAReformatThatChangesNothingKeepsTheRedoStack() throws {
        let model = try importedModel(reels: 3)
        let store = try XCTUnwrap(model.store)
        let ids = try sourcesInReelOrder(store)
        XCTAssertNotNil(model.reformatSubtitles(restyle, sourceIDs: ids))
        model.undo()
        XCTAssertTrue(store.canRedo)

        let reformat = try whatItAlreadyHas(store, ids)
        XCTAssertNil(model.reformatSubtitles(reformat, sourceIDs: ids))

        XCTAssertTrue(store.canRedo)
        XCTAssertFalse(store.canUndo)
    }

    /// Nothing ticked and nothing aimed at are both nothing to do.
    func testNothingTickedOrNothingAimedAtDoesNothing() throws {
        let model = try importedModel(reels: 1)
        let store = try XCTUnwrap(model.store)
        let ids = try sourcesInReelOrder(store)

        XCTAssertNil(model.reformatSubtitles(SubtitleReformat(), sourceIDs: ids))
        XCTAssertNil(model.reformatSubtitles(restyle, sourceIDs: []))
        XCTAssertNil(model.reformatSubtitles(restyle, sourceIDs: [UUID()]))

        XCTAssertFalse(store.canUndo)
        XCTAssertFalse(model.isDirty)
    }

    // MARK: One undo step

    /// Five reels reformatted are one act, so they are one ⌘Z — not five, and
    /// not four with the fifth reel left in the new look.
    func testOneUndoRestoresEveryTrackAndRedoReapplies() throws {
        let model = try importedModel(reels: 3)
        let store = try XCTUnwrap(model.store)
        let ids = try sourcesInReelOrder(store)
        XCTAssertEqual(ids.count, 3)
        let before = ids.map { store.exportTrack(for: $0) }

        let outcome = try XCTUnwrap(model.reformatSubtitles(restyle, sourceIDs: ids))

        XCTAssertEqual(outcome, SubtitleReformatOutcome(tracksChanged: 3, cuesChanged: 6,
                                                        slotsTakenOver: 0, skipped: 0))
        XCTAssertTrue(model.isDirty)
        for id in ids {
            XCTAssertEqual(size(store, id), "37")
            XCTAssertEqual(band(store, id), 12)
            XCTAssertEqual(store.project.subtitleSource(id)?.style.sizePoints, 37,
                           "the style that is saved follows the track")
        }

        model.undo()
        for (id, was) in zip(ids, before) {
            XCTAssertEqual(store.exportTrack(for: id)?.subtitles, was?.subtitles)
            XCTAssertEqual(store.exportTrack(for: id)?.metadata, was?.metadata)
        }
        XCTAssertFalse(store.canUndo, "one step")

        model.redo()
        for id in ids {
            XCTAssertEqual(size(store, id), "37")
            XCTAssertEqual(band(store, id), 12)
        }
    }

    /// A single-reel import ships the package's own file. Reformatting it
    /// takes the reel over — and undo has to give the reel back with the cues,
    /// or the project would be left writing the old look from the cues where
    /// it used to carry the file.
    func testUndoGivesTheReelBackToThePackageFile() throws {
        for standard in [DCPStandard.smpte, .interop] {
            let model = try importedModel(reels: 1, standard: standard)
            let store = try XCTUnwrap(model.store)
            let id = try XCTUnwrap(store.project.subtitleSources.first?.id)
            let slotBefore = store.project.compositions[0].reels[0].subtitle
            let bindingBefore = store.project.subtitleSource(id)?.binding
            XCTAssertNil(slotBefore?.sourceTrackID, "\(standard): the reel carries the file")
            XCTAssertNotNil(model.reformatTarget(for: id)?.slotToTakeOver, "\(standard)")

            let outcome = try XCTUnwrap(model.reformatSubtitles(restyle, sourceIDs: [id]))

            XCTAssertEqual(outcome.slotsTakenOver, 1, "\(standard)")
            XCTAssertEqual(store.project.compositions[0].reels[0].subtitle?.sourceTrackID, id,
                           "\(standard): the reel is now written from the cues")
            XCTAssertEqual(model.reformatTarget(for: id)?.carriage, .authored, "\(standard)")
            XCTAssertEqual(size(store, id), "37", "\(standard)")

            model.undo()
            XCTAssertEqual(store.project.compositions[0].reels[0].subtitle, slotBefore, "\(standard)")
            XCTAssertEqual(store.project.subtitleSource(id)?.binding, bindingBefore, "\(standard)")
            XCTAssertNotEqual(size(store, id), "37", "\(standard)")

            model.redo()
            XCTAssertEqual(store.project.compositions[0].reels[0].subtitle?.sourceTrackID, id,
                           "\(standard)")
            XCTAssertEqual(size(store, id), "37", "\(standard)")
        }
    }

    // MARK: A file is not taken over for nothing

    /// Taking a reel over costs Update DCP and replaces the package's own file
    /// with one written from what AlphaDCP reads. That is only owed when the
    /// reformat changes the track: ticking the size it already has must leave
    /// the reel exactly as the package made it.
    func testAPackageFileIsTakenOverOnlyWhenItsTrackChanges() throws {
        let model = try importedModel(reels: 1)
        let store = try XCTUnwrap(model.store)
        let id = try XCTUnwrap(store.project.subtitleSources.first?.id)
        let slot = store.project.compositions[0].reels[0].subtitle

        XCTAssertNil(model.reformatSubtitles(try whatItAlreadyHas(store, [id]), sourceIDs: [id]))
        XCTAssertEqual(store.project.compositions[0].reels[0].subtitle, slot)
        XCTAssertEqual(model.reformatPlan(try whatItAlreadyHas(store, [id]), sourceIDs: [id]).slotsToTakeOver, 0)

        XCTAssertEqual(model.reformatPlan(restyle, sourceIDs: [id]).slotsToTakeOver, 1,
                       "the confirmation is told before the reel is touched")
        XCTAssertEqual(store.project.compositions[0].reels[0].subtitle, slot, "a plan changes nothing")

        XCTAssertNotNil(model.reformatSubtitles(restyle, sourceIDs: [id]))
        XCTAssertEqual(store.project.compositions[0].reels[0].subtitle?.sourceTrackID, id)
    }

    // MARK: The cues the confirmation names apart

    /// "N cues placed apart from the others move with them" is the cues that
    /// move only because the box is ticked. A top title keeps the track
    /// default where it is while the box is off, so the cues on the band are
    /// stored as custom positions without the box and as the track's layout
    /// with it — at the same place in the package. Counted on the stored
    /// cues, the whole reel was "placed apart"; one cue is.
    func testOnlyTheCuesPlacedApartAreNamedInTheConfirmation() throws {
        let model = try importedModel(reels: 3)
        let store = try XCTUnwrap(model.store)
        let ids = try sourcesInReelOrder(store)
        var withATitle = try XCTUnwrap(store.track(for: ids[0]))
        var title = cue("Un titre en haut", from: 6, to: 8)
        title.verticalPosition = .safeArea(.top)
        title.useCustomPosition = true
        withATitle.subtitles.append(title)
        store.updateTrack(withATitle)

        var reformat = SubtitleReformat()
        reformat.verticalPosition = 12
        XCTAssertEqual(model.reformatOutliersMoved(reformat, sourceIDs: ids), 0, "the box is not ticked")
        reformat.movesCuesPlacedElsewhereVertically = true
        XCTAssertEqual(model.reformatOutliersMoved(reformat, sourceIDs: ids), 1)
    }

    // MARK: Subtitles that are left alone

    /// AlphaSUB's next save replaces the whole track with the copy it was
    /// handed, under a banner that says "Updated from AlphaSUB" — a reformat
    /// of a linked subtitle would be undone later without a word. It is
    /// skipped, counted, and its reels' siblings still go through.
    func testALinkedSubtitleIsSkipped() throws {
        let model = try importedModel(reels: 3)
        let store = try XCTUnwrap(model.store)
        let ids = try sourcesInReelOrder(store)
        // Behind the model's back: the fixture, not an edit.
        store.setHandoffLink(sourceID: ids[1],
                             archive: URL(fileURLWithPath: "/tmp/reformat-link.alphasub"))
        let linked = store.exportTrack(for: ids[1])

        let outcome = try XCTUnwrap(model.reformatSubtitles(restyle, sourceIDs: ids))

        XCTAssertEqual(outcome.tracksChanged, 2)
        XCTAssertEqual(outcome.skipped, 1)
        XCTAssertEqual(store.exportTrack(for: ids[1])?.subtitles, linked?.subtitles)
        XCTAssertEqual(store.exportTrack(for: ids[1])?.metadata, linked?.metadata)
        XCTAssertEqual(size(store, ids[0]), "37")
        XCTAssertEqual(size(store, ids[2]), "37")
    }

    /// The links being watched right now are the ones a save acts on. One of
    /// them is enough, whether or not the project has recorded it yet.
    func testASubtitleTheModelIsWatchingIsSkippedToo() throws {
        let model = try importedModel(reels: 1)
        let store = try XCTUnwrap(model.store)
        let id = try XCTUnwrap(store.project.subtitleSources.first?.id)
        model.linkedSubtitles = [id]

        XCTAssertEqual(model.reformatTarget(for: id)?.blocker, .linkedToAlphaSub)
        XCTAssertNil(model.reformatSubtitles(restyle, sourceIDs: [id]))
        XCTAssertFalse(store.canUndo)
        XCTAssertNil(store.project.compositions[0].reels[0].subtitle?.sourceTrackID,
                     "and its reel is not taken over either")
    }

    /// AlphaSUB's lock is protection against exactly this, and AlphaDCP has no
    /// control to lift it. A locked track is left as it is.
    func testALockedSubtitleIsSkipped() throws {
        let model = try importedModel(reels: 3)
        let store = try XCTUnwrap(model.store)
        let ids = try sourcesInReelOrder(store)
        var locked = try XCTUnwrap(store.track(for: ids[0]))
        locked.isLocked = true
        store.updateTrack(locked)
        let before = store.exportTrack(for: ids[0])

        let outcome = try XCTUnwrap(model.reformatSubtitles(restyle, sourceIDs: ids))

        XCTAssertEqual(outcome.tracksChanged, 2)
        XCTAssertEqual(outcome.skipped, 1)
        XCTAssertEqual(store.exportTrack(for: ids[0])?.subtitles, before?.subtitles)
        XCTAssertEqual(store.exportTrack(for: ids[0])?.metadata, before?.metadata)
        XCTAssertEqual(store.track(for: ids[0])?.isLocked, true)
    }

    // MARK: The confirmation was about something else

    /// The question stays on screen as long as the operator likes, and from a
    /// detached panel the rest of the app stays usable meanwhile. If the cues
    /// changed in that time — an AlphaSUB save, an undo — the counts they
    /// agreed to are no longer true: nothing is done, and they are told.
    func testACueChangeWhileTheQuestionWasUpCancelsTheReformat() throws {
        let model = try importedModel(reels: 3)
        let store = try XCTUnwrap(model.store)
        let ids = try sourcesInReelOrder(store)
        let asked = try question(model, restyle, ids)
        // Something else writes a track while the dialog is up.
        store.updateTrack(try XCTUnwrap(store.track(for: ids[0])))
        XCTAssertNotEqual(store.contentRevision, asked.revision)

        XCTAssertNil(model.reformatSubtitles(restyle, sourceIDs: ids, confirmed: asked))

        XCTAssertFalse(store.canUndo)
        XCTAssertFalse(model.isDirty)
        XCTAssertNotEqual(size(store, ids[0]), "37")
        XCTAssertEqual(model.message, changedMeanwhile)

        XCTAssertNotNil(model.reformatSubtitles(restyle, sourceIDs: ids,
                                                confirmed: try question(model, restyle, ids)),
                        "asked again, about what is there now, it goes through")
    }

    /// The cue content is not all a plan depends on. With the question up on
    /// a detached panel, the operator drops the subtitle's own file back on
    /// its reel in the main window: no cue changes, and the reel now ships the
    /// file. Planned again at "yes", the reformat would take that reel over —
    /// under a button that read plain "Reformat", with none of what a
    /// take-over costs having been said. Nothing is done.
    func testAFilePutOnTheReelWhileTheQuestionWasUpCancelsTheReformat() throws {
        let model = try importedModel(reels: 3)
        let store = try XCTUnwrap(model.store)
        let ids = try sourcesInReelOrder(store)
        let composition = store.project.compositions[0]
        let asked = try question(model, restyle, [ids[1]])
        XCTAssertEqual(asked.changing.map(\.slotToTakeOver), [nil], "asked about a reel written from its cues")

        // A multi-reel import pools no subtitle file — its reels name their
        // tracks — so the operator has brought the reel's own file into the
        // Assets, and now drops it on the reel.
        let path = try XCTUnwrap(store.project.subtitleSource(ids[1])?.sourceAssetPath)
        let authored = try XCTUnwrap(composition.reels[1].subtitle)
        let pooled = store.addPoolAsset(DCPPoolAsset(
            name: (path as NSString).lastPathComponent, kind: .subtitle, path: path,
            editRateNum: authored.editRateNum, editRateDen: authored.editRateDen,
            durationEditUnits: authored.duration))
        XCTAssertTrue(store.placePoolAsset(pooled, onReel: 1, of: composition.uuid))
        let slot = store.project.compositions[0].reels[1].subtitle
        XCTAssertNil(slot?.sourceTrackID, "the reel ships the file again")
        XCTAssertEqual(store.contentRevision, asked.revision, "the premise: no cue changed")
        XCTAssertEqual(model.reformatPlan(restyle, sourceIDs: [ids[1]]).slotsToTakeOver, 1,
                       "the premise: reformatting now takes the reel over")

        XCTAssertNil(model.reformatSubtitles(restyle, sourceIDs: [ids[1]], confirmed: asked))

        XCTAssertEqual(store.project.compositions[0].reels[1].subtitle, slot, "the reel was not taken over")
        XCTAssertFalse(store.canUndo)
        XCTAssertNotEqual(size(store, ids[1]), "37")
        XCTAssertEqual(model.message, changedMeanwhile)

        // Asked again, the dialog is the one that names the take-over.
        let again = try question(model, restyle, [ids[1]])
        XCTAssertNotNil(again.changing.first?.slotToTakeOver)
        XCTAssertEqual(model.reformatSubtitles(restyle, sourceIDs: [ids[1]], confirmed: again)?.slotsTakenOver, 1)
    }

    /// "Reformat 2 subtitle tracks?" is about two tracks. A third one in
    /// scope that stops being edited in AlphaSUB while the question is up
    /// would be rewritten too, and one that starts being edited would drop
    /// out — and either way the band, pooled over the tracks that may be
    /// reformatted, is no longer the one the counts were worked out with.
    func testATrackJoiningOrLeavingWhileTheQuestionWasUpCancelsTheReformat() throws {
        let model = try importedModel(reels: 3)
        let store = try XCTUnwrap(model.store)
        let ids = try sourcesInReelOrder(store)
        let archive = URL(fileURLWithPath: "/tmp/reformat-meanwhile.alphasub")
        store.setHandoffLink(sourceID: ids[1], archive: archive)

        let two = try question(model, restyle, ids)
        XCTAssertEqual(two.changing.map(\.sourceID), [ids[0], ids[2]])
        store.removeHandoffLink(sourceID: ids[1])
        XCTAssertEqual(store.contentRevision, two.revision, "the premise: no cue changed")
        XCTAssertNil(model.reformatSubtitles(restyle, sourceIDs: ids, confirmed: two))
        XCTAssertEqual(model.message, changedMeanwhile)

        model.dismissMessage()
        let three = try question(model, restyle, ids)
        XCTAssertEqual(three.changing.count, 3)
        store.setHandoffLink(sourceID: ids[2], archive: archive)
        XCTAssertNil(model.reformatSubtitles(restyle, sourceIDs: ids, confirmed: three))
        XCTAssertEqual(model.message, changedMeanwhile)

        XCTAssertFalse(store.canUndo)
        for id in ids { XCTAssertNotEqual(size(store, id), "37") }
    }

    /// A track can join the ones the band is pooled over without being changed
    /// itself — it already has the look. The same tracks change, but where
    /// they were to move was worked out without it, so the "yes" was to a
    /// survey that is no longer the one in force.
    func testATrackJoiningTheSurveyWithoutChangingCancelsTheReformatToo() throws {
        let model = try importedModel(reels: 3)
        let store = try XCTUnwrap(model.store)
        let ids = try sourcesInReelOrder(store)
        XCTAssertNotNil(model.reformatSubtitles(restyle, sourceIDs: [ids[1]]), "reel 2 already has the look")
        store.setHandoffLink(sourceID: ids[1],
                             archive: URL(fileURLWithPath: "/tmp/reformat-survey.alphasub"))
        model.dismissMessage()

        let asked = try question(model, restyle, ids)
        XCTAssertEqual(asked.changing.map(\.sourceID), [ids[0], ids[2]])
        XCTAssertEqual(asked.surveyedSourceIDs, [ids[0], ids[2]])
        store.removeHandoffLink(sourceID: ids[1])
        XCTAssertEqual(model.reformatPlan(restyle, sourceIDs: ids).entries.map(\.target.sourceID),
                       [ids[0], ids[2]], "the premise: the same tracks change")

        XCTAssertNil(model.reformatSubtitles(restyle, sourceIDs: ids, confirmed: asked))

        XCTAssertEqual(model.message, changedMeanwhile)
        XCTAssertNotEqual(size(store, ids[0]), "37")
    }

    /// A "yes" that can no longer be carried out at all is still a "yes" that
    /// was not: the only track in the question goes to AlphaSUB meanwhile, the
    /// plan is empty, and saying nothing would leave the operator believing
    /// the reformat happened.
    func testAQuestionWithNothingLeftToDoIsAnsweredToo() throws {
        let model = try importedModel(reels: 1)
        let store = try XCTUnwrap(model.store)
        let id = try XCTUnwrap(store.project.subtitleSources.first?.id)
        let asked = try question(model, restyle, [id])
        model.linkedSubtitles = [id]

        XCTAssertNil(model.reformatSubtitles(restyle, sourceIDs: [id], confirmed: asked))

        XCTAssertEqual(model.message, changedMeanwhile)
        XCTAssertFalse(store.canUndo)
        XCTAssertNil(store.project.compositions[0].reels[0].subtitle?.sourceTrackID)
    }

    /// Only what the question was about counts. A rename in the Assets, a
    /// picture brought in — the operator went on working — changes nothing
    /// the reformat would do, and the "yes" still stands.
    func testAnEditThatDoesNotConcernTheQuestionDoesNotCancelIt() throws {
        let model = try importedModel(reels: 3)
        let store = try XCTUnwrap(model.store)
        let ids = try sourcesInReelOrder(store)
        let asked = try question(model, restyle, ids)

        let picture = store.addPoolAsset(DCPPoolAsset(name: "j2c.mxf", kind: .picture,
                                                      path: "/pkg/j2c.mxf"))
        store.renamePoolAsset(picture, to: "Reel 1 picture")

        XCTAssertEqual(model.reformatSubtitles(restyle, sourceIDs: ids, confirmed: asked)?.tracksChanged, 3)
    }

    // MARK: The other CPLs

    /// Duplicate CPL copies the reels with their subtitle references, so the
    /// variant and the original carry the same subtitles — one track each —
    /// and a reformat made "in this CPL" is made in both. The tab has to name
    /// the other one; this is where it gets the names. And a CPL that comes
    /// to carry the subtitle while the question is up was not in the question.
    func testTheOtherCPLsCarryingTheSubtitlesAreNamed() throws {
        let model = try importedModel(reels: 3)
        let store = try XCTUnwrap(model.store)
        let ids = try sourcesInReelOrder(store)
        let original = store.project.compositions[0]
        func targets() -> [SubtitleReformatTarget] { ids.compactMap { model.reformatTarget(for: $0) } }
        XCTAssertEqual(model.reformatOtherCompositionTitles(for: targets()), [], "one CPL: nothing to add")

        let asked = try question(model, restyle, ids)
        model.duplicateComposition(original.uuid)
        let copy = try XCTUnwrap(store.project.compositions.first { $0.uuid != original.uuid })
        XCTAssertNotEqual(copy.title, original.title)

        model.selectedCompositionID = original.uuid
        XCTAssertEqual(model.reformatOtherCompositionTitles(for: targets()), [copy.title])
        XCTAssertEqual(model.reformatOtherCompositionTitles(for: [targets()[0]]), [copy.title])
        model.selectedCompositionID = copy.uuid
        XCTAssertEqual(model.reformatOtherCompositionTitles(for: targets()), [original.title])

        // The question was put before the copy existed and said nothing of it.
        model.dismissMessage()
        XCTAssertNil(model.reformatSubtitles(restyle, sourceIDs: ids, confirmed: asked))
        XCTAssertEqual(model.message, changedMeanwhile)

        // A subtitle picked in the Assets while a CPL that does not carry it
        // is on screen: every CPL that does is "another one".
        let elsewhere = store.addComposition(DCPComposition(uuid: UUID(), standard: .smpte, title: "Trailer"))
        model.selectedCompositionID = elsewhere
        XCTAssertEqual(model.reformatOtherCompositionTitles(for: targets()), [original.title, copy.title])
        // …and with a single CPL carrying it there is no second one to name.
        store.removeComposition(copy.uuid)
        XCTAssertEqual(model.reformatOtherCompositionTitles(for: targets()), [])
    }

    // MARK: What the package then carries

    /// The promise the whole tab makes: the next package carries the
    /// reformat. Followed all the way for the case that needs a take-over — a
    /// single-reel import, whose reel ships the package's own file — in both
    /// standards and into both: the carriage decision, the request the export
    /// plans, the attributes the exporter writes, and the package read back.
    /// And undo gives the next package its own file back.
    func testAReformattedSingleReelImportIsWhatThePackageCarries() throws {
        for imported in [DCPStandard.smpte, .interop] {
            for exported in [DCPStandard.smpte, .interop] {
                let label = "\(imported) import exported as \(exported)"
                let model = try importedModel(reels: 1, standard: imported)
                let store = try XCTUnwrap(model.store)
                let id = try XCTUnwrap(store.project.subtitleSources.first?.id)
                let before = try exportPlan(store, as: exported).request.versions[0].reels[0]
                let shipsItsOwnMXF = imported == .smpte && exported == .smpte
                XCTAssertEqual(before.passthroughMXF != nil, shipsItsOwnMXF, label)
                let was = try written(try XCTUnwrap(store.exportTrack(for: id)), as: exported)
                XCTAssertFalse(was.sizes.contains("37"), "\(label): the premise")
                XCTAssertNotEqual(was.vpositions.min(), 12, "\(label): the premise")

                XCTAssertEqual(model.reformatSubtitles(restyle, sourceIDs: [id])?.slotsTakenOver, 1, label)

                let composition = store.project.compositions[0]
                XCTAssertEqual(
                    DCPReelSubtitleCarriage.decide(reel: composition.reels[0], of: composition,
                                                   in: store.project, standard: exported,
                                                   loadedTrackIDs: Set(store.allTracks().keys)),
                    .projectTrack(id), label)

                let plan = try exportPlan(store, as: exported)
                XCTAssertTrue(plan.blockers.isEmpty, "\(label): \(plan.blockers)")
                let reel = plan.request.versions[0].reels[0]
                XCTAssertFalse(reel.isAbsent, label)
                XCTAssertNil(reel.passthroughMXF, "\(label): the imported file would not carry the reformat")
                XCTAssertEqual(reel.track.metadata[DCPSubtitleStyle.Key.size], "37", label)
                let attributes = try written(reel.track, as: exported)
                XCTAssertEqual(attributes.sizes, ["37"], label)
                // The lowest line of every cue is at the new height; the
                // two-line cue's upper line is stacked above it.
                XCTAssertEqual(attributes.vpositions.min(), 12, label)
                XCTAssertEqual(attributes.vpositions.count, 2, label)

                let out = try DCPPackageWriter.write(
                    plan.request, into: root.appendingPathComponent("out-\(UUID().uuidString)"))
                let back = try DCPPackageReader.read(packageURL: out.packageURL)
                let carried = try XCTUnwrap(back.tracks.first, "\(label): the package lost its subtitle")
                XCTAssertEqual(carried.subtitles.count, 2, label)
                XCTAssertEqual(carried.metadata[DCPSubtitleStyle.Key.size], "37", label)
                XCTAssertEqual(SubtitleReformat.survey(of: [carried]).bandPosition, 12, label)

                model.undo()
                let undone = try exportPlan(store, as: exported).request.versions[0].reels[0]
                XCTAssertEqual(undone.passthroughMXF != nil, shipsItsOwnMXF, label)
                if !shipsItsOwnMXF {
                    XCTAssertEqual(undone.track.metadata, before.track.metadata, label)
                    XCTAssertEqual(undone.track.subtitles, before.track.subtitles, label)
                }
            }
        }
    }

    /// …and only for the subtitle that was reformatted. Two CPLs of a package
    /// can name one subtitle asset; the reader parses it once per CPL, so
    /// each CPL has its own track of it. Reformatting the first CPL's takes
    /// over that CPL's reel alone, and the second CPL has to leave as it
    /// came. Its reel used to be written from the FIRST track read from the
    /// file — the reformatted one — while the tab and the viewer showed the
    /// second CPL untouched.
    func testAReformatReachesOnlyTheCPLItWasMadeIn() throws {
        for imported in [DCPStandard.smpte, .interop] {
            let package = try writePackage(reels: 1, standard: imported)
            let model = try importedModel(package)
            let store = try XCTUnwrap(model.store)
            let first = try XCTUnwrap(store.project.subtitleSources.first)
            let ov = store.project.compositions[0]

            // What the reader makes of a second CPL naming the same asset:
            // the same slot, and the file parsed again into a track of its own.
            var vf = ov
            vf.uuid = UUID()
            vf.title = "Film VF"
            for index in vf.reels.indices { vf.reels[index].uuid = UUID() }
            store.addComposition(vf)
            let parsedAgain = try XCTUnwrap(try DCPPackageReader.read(packageURL: package).tracks.first)
            XCTAssertNotEqual(parsedAgain.id, first.id)
            store.addSource(DCPSubtitleSource(
                id: parsedAgain.id, name: "VF", language: parsedAgain.language.rawValue,
                origin: .embedded(entry: DCPProjectArchive.embeddedEntry(for: parsedAgain.id)),
                binding: .compositionTime,
                style: DCPSubtitleStyle.extract(from: parsedAgain),
                cachedCueCount: parsedAgain.subtitles.count,
                sourceFormat: parsedAgain.formatOrigin,
                compositionID: vf.uuid,
                sourceAssetPath: parsedAgain.metadata[DCPPackageReader.sourceAssetMetadataKey]), track: parsedAgain)
            let second = parsedAgain.id
            XCTAssertEqual(store.project.subtitleSource(second)?.sourceAssetPath, first.sourceAssetPath,
                           "\(imported): the premise — two tracks read from one file")
            XCTAssertEqual(model.reformatTarget(for: second)?.carriedByCompositionIDs, [vf.uuid], "\(imported)")
            let untouched = try XCTUnwrap(store.exportTrack(for: second))

            let outcome = try XCTUnwrap(model.reformatSubtitles(restyle, sourceIDs: [first.id]), "\(imported)")
            XCTAssertEqual(outcome.slotsTakenOver, 1, "\(imported)")
            XCTAssertNil(store.project.compositions[1].reels[0].subtitle?.sourceTrackID,
                         "\(imported): the other CPL's reel still ships the file")

            for exported in [DCPStandard.smpte, .interop] {
                let label = "\(imported) import exported as \(exported)"
                let versions = try exportPlan(store, as: exported).request.versions
                XCTAssertEqual(versions.count, 2, label)
                XCTAssertEqual(try written(versions[0].reels[0].track, as: exported).sizes, ["37"], label)

                let other = versions[1].reels[0]
                XCTAssertFalse(other.isAbsent, label)
                if imported == .smpte && exported == .smpte {
                    XCTAssertNotNil(other.passthroughMXF, "\(label): its own MXF, as it came")
                    continue
                }
                XCTAssertNil(other.passthroughMXF, label)
                XCTAssertEqual(other.track.id, second, "\(label): written from its own track")
                XCTAssertEqual(other.track.metadata[DCPSubtitleStyle.Key.size],
                               untouched.metadata[DCPSubtitleStyle.Key.size], label)
                XCTAssertEqual(try written(other.track, as: exported).sizes,
                               try written(untouched, as: exported).sizes, label)
                XCTAssertEqual(try written(other.track, as: exported).vpositions,
                               try written(untouched, as: exported).vpositions, label)
                XCTAssertNotEqual(try written(other.track, as: exported).vpositions.min(), 12, label)
            }
        }
    }

    // MARK: After the act

    /// The act is deliberate each time: once it has happened every tick is
    /// cleared, the footer can say it happened, and it says so in a banner
    /// that names the subtitle.
    func testASuccessfulReformatClearsTheTicksAndSaysSo() throws {
        let model = try importedModel(reels: 1)
        let store = try XCTUnwrap(model.store)
        let id = try XCTUnwrap(store.project.subtitleSources.first?.id)
        let draft = model.subtitleReformatDraft
        draft.reformat = restyle
        draft.seed(vertical: 20, horizontal: nil, for: [id])

        let outcome = try XCTUnwrap(model.reformatSubtitles(restyle, sourceIDs: [id]))

        XCTAssertTrue(draft.reformat.isEmpty)
        XCTAssertNil(draft.seededVertical(for: [id]))
        XCTAssertEqual(draft.lastOutcome, outcome)
        XCTAssertTrue(draft.showsOutcome(for: id, revision: store.contentRevision))
        let name = try XCTUnwrap(store.project.subtitleSource(id)?.name)
        // No cue count: the one at hand is every cue of the track, which is
        // not what the dry run counted (see `testTheQuestionRepeatsTheDryRun…`).
        XCTAssertEqual(model.message, "“\(name)” reformatted.")

        // "Undo puts everything back" stops being true the moment it is used.
        model.undo()
        XCTAssertFalse(draft.showsOutcome(for: id, revision: store.contentRevision))
    }

    /// …and the line belongs to the last press of the button: it goes when the
    /// operator starts ticking for the next one.
    func testTickingAgainEndsTheReformattedLine() throws {
        let model = try importedModel(reels: 1)
        let id = try XCTUnwrap(model.store?.project.subtitleSources.first?.id)
        XCTAssertNotNil(model.reformatSubtitles(restyle, sourceIDs: [id]))
        XCTAssertNotNil(model.subtitleReformatDraft.lastOutcome)

        model.subtitleReformatDraft.reformat.bold = true

        XCTAssertNil(model.subtitleReformatDraft.lastOutcome)
    }

    /// Several tracks are counted, not named.
    func testSeveralTracksAreReportedByCount() throws {
        let model = try importedModel(reels: 3)
        let ids = try sourcesInReelOrder(try XCTUnwrap(model.store))

        XCTAssertNotNil(model.reformatSubtitles(restyle, sourceIDs: ids))

        XCTAssertEqual(model.message, "3 subtitle tracks reformatted.")
    }

    /// Ticks made for one project's subtitles mean nothing in the next, and
    /// the track its Subtitles tab was showing is not in it.
    func testAnotherProjectStartsWithNothingTicked() throws {
        let model = try importedModel(reels: 1)
        model.subtitleReformatDraft.reformat = restyle
        model.subtitleReformatDraft.scope = .composition
        model.inspectedSubtitleSourceID = model.store?.project.subtitleSources.first?.id

        model.createProject(title: "Next", profile: .smpteBv21, fps: 24)

        XCTAssertTrue(model.subtitleReformatDraft.reformat.isEmpty)
        XCTAssertEqual(model.subtitleReformatDraft.scope, .track)
        XCTAssertNil(model.inspectedSubtitleSourceID)
    }

    // MARK: Which subtitle

    /// The Assets / outline selection when it is a subtitle; otherwise the
    /// track the Subtitles tab is showing — a cue is a « sous-titre » too, and
    /// someone reading cues there believes a subtitle is selected.
    func testTheTargetIsTheSelectionOrElseTheTrackTheSubtitlesTabShows() throws {
        let model = try importedModel(reels: 3)
        let store = try XCTUnwrap(model.store)
        let ids = try sourcesInReelOrder(store)
        let picture = store.addPoolAsset(DCPPoolAsset(name: "j2c.mxf", kind: .picture,
                                                      path: "/pkg/j2c.mxf"))

        model.selectedBinItemID = nil
        model.inspectedSubtitleSourceID = nil
        XCTAssertEqual(model.reformatTargetResolution(), .none)

        model.inspectedSubtitleSourceID = ids[1]
        XCTAssertEqual(model.reformatTargetResolution(), model.reformatTarget(for: ids[1]).map { .target($0) })

        // A picture selected in the Assets is not a subtitle: still the tab's.
        model.selectedBinItemID = picture
        XCTAssertEqual(model.reformatTargetResolution(), model.reformatTarget(for: ids[1]).map { .target($0) })

        model.selectedBinItemID = ids[2]
        XCTAssertEqual(model.reformatTargetResolution(), model.reformatTarget(for: ids[2]).map { .target($0) })

        // A subtitle file with no cues is said to be one, not replaced by
        // whatever the other tab happens to show.
        let opaque = store.addPoolAsset(DCPPoolAsset(name: "encrypted.mxf", kind: .subtitle,
                                                     path: "/pkg/encrypted.mxf"))
        model.selectedBinItemID = opaque
        XCTAssertEqual(model.reformatTargetResolution(), .opaque(name: "encrypted.mxf"))
    }

    /// "This track" is the target; "All tracks of this CPL" is the target and
    /// every sibling, the ones that will be skipped included, so the tab can
    /// count them instead of quietly offering fewer.
    func testTheWideScopeIsTheTargetAndItsSiblings() throws {
        let model = try importedModel(reels: 3)
        let store = try XCTUnwrap(model.store)
        let ids = try sourcesInReelOrder(store)
        store.setHandoffLink(sourceID: ids[2],
                             archive: URL(fileURLWithPath: "/tmp/reformat-scope.alphasub"))
        let target = try XCTUnwrap(model.reformatTarget(for: ids[1]))

        XCTAssertEqual(model.reformatScopeIDs(for: target, scope: .track), [ids[1]])
        XCTAssertEqual(model.reformatScopeIDs(for: target, scope: .composition),
                       [ids[1], ids[0], ids[2]])
        let (tracks, skipped) = model.reformattableTracks(among: [ids[1], ids[0], ids[2]])
        XCTAssertEqual(tracks.map { $0.target.sourceID }, [ids[1], ids[0]])
        XCTAssertEqual(skipped, 1)
    }

    // MARK: Staying on Reformat

    /// A click in the Assets opens Inspect — "what is this?". From Reformat, a
    /// click on a subtitle is choosing what to reformat next, so the tab
    /// stays; on anything else it still goes. And nothing here can send the
    /// inspector TO Reformat: the rule only answers for a pane already on it.
    func testPickingAnotherSubtitleStaysOnReformat() throws {
        let model = try importedModel(reels: 1)
        let store = try XCTUnwrap(model.store)
        let source = try XCTUnwrap(store.project.subtitleSources.first?.id)
        let picture = store.addPoolAsset(DCPPoolAsset(name: "j2c.mxf", kind: .picture,
                                                      path: "/pkg/j2c.mxf"))
        let unreadable = store.addPoolAsset(DCPPoolAsset(name: "encrypted.mxf", kind: .subtitle,
                                                         path: "/pkg/encrypted.mxf"))
        func stays(_ id: UUID?, onReformat: Bool = true, in store: DCPProjectStore? = store) -> Bool {
            AlphaDCPModel.inspectorStaysOnReformat(showingReformat: onReformat,
                                                   selecting: id, in: store)
        }

        XCTAssertTrue(stays(source))
        XCTAssertTrue(stays(unreadable), "the tab explains a file it cannot read; Inspect would not")
        XCTAssertFalse(stays(picture))
        XCTAssertFalse(stays(UUID()))
        XCTAssertFalse(stays(nil))
        XCTAssertFalse(stays(source, onReformat: false))
        XCTAssertFalse(stays(source, in: nil))

        // The file the single reel carries is the subtitle too.
        let path = try XCTUnwrap(store.project.compositions[0].reels[0].subtitle?.filePath)
        let pooled = try XCTUnwrap(store.project.assetPool.assets.first {
            $0.kind == .subtitle && URL(fileURLWithPath: $0.path).standardizedFileURL.path
                == URL(fileURLWithPath: path).standardizedFileURL.path
        }, "the import pools the reel's subtitle file")
        XCTAssertTrue(stays(pooled.id))
        model.selectedBinItemID = pooled.id
        XCTAssertEqual(model.reformatTargetResolution(), model.reformatTarget(for: source).map { .target($0) },
                       "and the outline's click on it targets the cues read from it")
    }

    // MARK: The cue on screen

    /// "Use the Cue at the Playhead" copies where the cue on screen sits.
    /// Found through the layers the overlay draws, and only among the
    /// subtitles the tab is aimed at.
    func testTheCueAtThePlayheadGivesItsPlacement() throws {
        let model = try importedModel(reels: 1)
        let store = try XCTUnwrap(model.store)
        let id = try XCTUnwrap(store.project.subtitleSources.first?.id)
        XCTAssertEqual(model.playbackEngine.currentTime, 0)
        let track = try XCTUnwrap(store.exportTrack(for: id))
        let expected = SubtitleReformat.placement(of: track.subtitles[0], in: track)

        let found = try XCTUnwrap(model.cuePlacementAtPlayhead(for: id))

        XCTAssertNotNil(found.vertical)
        XCTAssertEqual(found.vertical, expected.vertical)
        XCTAssertEqual(found.horizontal, expected.horizontal)
        XCTAssertNil(model.cuePlacementAtPlayhead(for: UUID()), "another subtitle's cue is not this one's")
        XCTAssertNil(model.cuePlacementAtPlayhead(among: []))
    }

    // MARK: The dry run's wording

    /// A key the file did not state is written even when the value is the one
    /// the exporter would have used — stating it is the change. Shown as
    /// "1.00 → 1.00" it would read as a row that does nothing.
    func testAKeyStatedForTheFirstTimeIsNotShownAsChangingFromItself() {
        var reformat = SubtitleReformat()
        reformat.aspectAdjust = 1
        reformat.fontSize = 40
        let impact = SubtitleReformat.Impact(
            styleChanges: [.init(key: DCPSubtitleStyle.Key.size, from: "42", to: "40"),
                           .init(key: DCPSubtitleStyle.Key.aspect, from: "1.00", to: "1.00"),
                           .init(key: DCPSubtitleStyle.Key.effectSize, from: "1.5", to: "1.50"),
                           .init(key: DCPSubtitleStyle.Key.effect, from: nil, to: "border")],
            tracksChanged: 1, cuesInChangedTracks: 2)

        XCTAssertEqual(SubtitleReformatView.dryRunLines(impact, reformat: reformat),
                       ["Font size: 42 → 40",
                        "Aspect: stated as 1.00",
                        "Thickness: stated as 1.50",
                        "Effect: several values → Outline"])
    }

    /// The moves are counted on what an exporter writes, and a track whose
    /// default alone is out of line still gets a line: the button must not be
    /// on over an empty footer.
    func testTheDryRunCountsTheCuesThatMoveAndNeverComesBackEmpty() {
        var reformat = SubtitleReformat()
        reformat.verticalPosition = 8
        reformat.horizontal = .init(anchor: .left, offset: 10)

        XCTAssertEqual(SubtitleReformatView.dryRunLines(
            .init(cuesMovedVertically: 1206, cuesMovedHorizontally: 1,
                  tracksChanged: 1, cuesInChangedTracks: 1243), reformat: reformat),
                       ["Vertical position: \(1206.formatted()) cues move to 8%",
                        "Horizontal position: 1 cue moves to Left 10%"])
        XCTAssertEqual(SubtitleReformatView.dryRunLines(
            .init(tracksChanged: 1, cuesInChangedTracks: 3), reformat: reformat),
                       ["No cue moves: only the track's default position is rewritten."])
    }

    // MARK: - What the tab says
    //
    // The view resolves everything in its body, so what it words — the
    // header's warnings, the footer, the question — is asked of the real view
    // here, through the same functions the body calls, without a window.

    /// The form as the tab would draw it now, for the subtitle the tab is
    /// about.
    private func form(_ model: AlphaDCPModel,
                      file: StaticString = #filePath, line: UInt = #line) throws
        -> (view: SubtitleReformatView, c: SubtitleReformatView.Context) {
        let view = SubtitleReformatView(model: model)
        guard case .target(let target) = model.reformatTargetResolution() else {
            XCTFail("the tab is not about a subtitle", file: file, line: line)
            throw XCTSkip("no target")
        }
        let store = try XCTUnwrap(model.store, file: file, line: line)
        let source = try XCTUnwrap(store.project.subtitleSource(target.sourceID), file: file, line: line)
        return (view, view.context(store: store, target: target, source: source))
    }

    /// Puts each of these reels' own subtitle file back on the reel, as an
    /// operator would from the Assets: the reel then ships the file again.
    private func shipTheFile(onReels reels: [Int], of store: DCPProjectStore, _ ids: [UUID]) throws {
        let composition = store.project.compositions[0]
        for reel in reels {
            let path = try XCTUnwrap(store.project.subtitleSource(ids[reel])?.sourceAssetPath)
            let authored = try XCTUnwrap(composition.reels[reel].subtitle)
            let pooled = store.addPoolAsset(DCPPoolAsset(
                name: (path as NSString).lastPathComponent, kind: .subtitle, path: path,
                editRateNum: authored.editRateNum, editRateDen: authored.editRateDen,
                durationEditUnits: authored.duration))
            XCTAssertTrue(store.placePoolAsset(pooled, onReel: reel, of: composition.uuid))
        }
    }

    // MARK: A typed number

    /// The rule of the number fields: the text stands for a value inside the
    /// row's range, to the decimals the row keeps, with a comma accepted —
    /// and for nothing while it is not a number yet, so half-typed text
    /// leaves the draft where it was.
    func testTypedTextStandsForTheNumberTheRowKeeps() {
        func value(_ text: String) -> Double? {
            ReformatNumberEntry.value(typed: text, in: 1...50, decimals: 1)
        }
        XCTAssertEqual(value("12"), 12)
        XCTAssertEqual(value("12."), 12)
        XCTAssertEqual(value("7,5"), 7.5)
        XCTAssertEqual(value(" 8.5 "), 8.5)
        XCTAssertEqual(value("12.34"), 12.3, "what the row keeps, so the draft and the field cannot differ by a rounding")
        XCTAssertEqual(value("200"), 50)
        XCTAssertEqual(value("0"), 1)
        XCTAssertNil(value(""))
        XCTAssertNil(value("1e"))
        XCTAssertNil(value("-"))
        XCTAssertNil(value("nan"))
        XCTAssertEqual(ReformatNumberEntry.value(typed: "40.6", in: 8...96, decimals: 0), 41)
        XCTAssertEqual(ReformatNumberEntry.text(for: 12, decimals: 1), "12.0")
        XCTAssertEqual(ReformatNumberEntry.text(for: 1, decimals: 2), "1.00")
    }

    /// A click on "Reformat Subtitles…" does not take the focus from a text
    /// field, and the field used to hand over what was typed only on Return
    /// or on losing the focus. So "12" typed over a ticked 20 and the button
    /// pressed straight away reformatted to 20 under a field that said 12 —
    /// and a number typed into an unticked row ticked nothing, leaving the
    /// button off. Then the write that came with the next loss of focus ticked
    /// the row again, just after the apply had cleared every tick.
    ///
    /// Typed here through the real field editor of the real view, with no
    /// Return and no Tab: the draft has it, the question is about it, it is
    /// what is applied, and leaving the field afterwards ticks nothing.
    func testANumberTypedIsWhatIsAskedAndAppliedWithoutReturnOrTab() throws {
        let model = try importedModel(reels: 1)
        let store = try XCTUnwrap(model.store)
        let id = try XCTUnwrap(store.project.subtitleSources.first?.id)
        let draft = model.subtitleReformatDraft
        model.selectedBinItemID = id
        draft.reformat.verticalPosition = 20

        let size = CGSize(width: 320, height: 1400)
        let host = NSHostingView(rootView: SubtitleReformatView(model: model)
            .frame(width: size.width, height: size.height))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.layoutIfNeeded()
        defer { window.close() }
        func pump(_ seconds: TimeInterval = 0.4) {
            RunLoop.main.run(until: Date().addingTimeInterval(seconds))
        }
        func fields(in view: NSView) -> [NSTextField] {
            ((view as? NSTextField).map { $0.isEditable ? [$0] : [] } ?? [])
                + view.subviews.flatMap(fields(in:))
        }
        func type(_ text: String, into field: NSTextField) throws {
            XCTAssertTrue(window.makeFirstResponder(field))
            let editor = try XCTUnwrap(window.fieldEditor(true, for: field) as? NSTextView)
            editor.selectAll(nil)
            editor.insertText(text, replacementRange: editor.selectedRange())
            pump()
        }
        pump()

        // The ticked row: 12 typed over 20.
        let vertical = try XCTUnwrap(fields(in: host).first { $0.stringValue == "20.0" },
                                     "the Vertical position field")
        try type("12", into: vertical)
        XCTAssertEqual(vertical.stringValue, "12", "left as typed")
        XCTAssertEqual(draft.reformat.verticalPosition, 12, "the draft has what the field shows")

        // An unticked row: typing a number into it is saying it should apply.
        XCTAssertNil(draft.reformat.fontSize)
        let shownSize = SubtitleReformat.survey(of: [try XCTUnwrap(store.exportTrack(for: id))]).size.shownValue
        let fontSize = try XCTUnwrap(fields(in: host).first { $0.stringValue == shownSize },
                                     "the Font size field, showing \(shownSize)")
        try type("44", into: fontSize)
        XCTAssertEqual(draft.reformat.fontSize, 44, "typing ticks the row")
        // …and text that is not a number leaves it where it was.
        try type("", into: fontSize)
        XCTAssertEqual(draft.reformat.fontSize, 44)

        // The button is pressed with the focus still in a field.
        let (view, c) = try form(model)
        XCTAssertEqual(view.footerState(c), .changes(["Font size: \(shownSize) → 44",
                                                      "Vertical position: 2 cues move to 12%"]))
        let asked = try XCTUnwrap(view.pendingReformat(c))
        XCTAssertTrue(asked.message.contains("Vertical position: 2 cues move to 12%"), asked.message)
        XCTAssertNotNil(model.reformatSubtitles(asked.reformat, sourceIDs: asked.sourceIDs,
                                                confirmed: asked.confirmed))
        XCTAssertEqual(band(store, id), 12)
        XCTAssertEqual(self.size(store, id), "44")
        XCTAssertTrue(draft.reformat.isEmpty, "the apply cleared every tick")

        // Leaving the field after the apply only tidies its text.
        pump()
        XCTAssertTrue(window.makeFirstResponder(nil))
        pump()
        XCTAssertTrue(draft.reformat.isEmpty, "a field losing the focus writes nothing")
        XCTAssertEqual(fontSize.stringValue, "44", "and shows the value in force")
    }

    // MARK: The question and the banner

    /// The dialog is the consent, so it says what the footer said. It used to
    /// open with "N cues are rewritten with the ticked settings", N being
    /// every cue of the track: over a dry run of "2 cues move to 12%" on a
    /// track with a third cue raised by hand and left out, that read as the
    /// raised cue being moved too. Now the first paragraph IS the dry run,
    /// and neither the dialog nor the banner states a count of its own.
    func testTheQuestionRepeatsTheDryRunAndCountsNothingElse() throws {
        let model = try importedModel(reels: 3)
        let store = try XCTUnwrap(model.store)
        let id = try sourcesInReelOrder(store)[0]
        var raised = try XCTUnwrap(store.track(for: id))
        var title = cue("Un titre en haut", from: 6, to: 8)
        title.verticalPosition = .safeArea(.top)
        title.useCustomPosition = true
        raised.subtitles.append(title)
        store.updateTrack(raised)
        model.selectedBinItemID = id
        model.subtitleReformatDraft.reformat.verticalPosition = 12

        let (view, c) = try form(model)
        guard case .changes(let dryRun) = view.footerState(c) else {
            return XCTFail("the footer shows a dry run, not \(view.footerState(c))")
        }
        XCTAssertEqual(dryRun, ["Vertical position: 2 cues move to 12%"], "the raised cue is left out")

        let asked = try XCTUnwrap(view.pendingReformat(c))
        let paragraphs = asked.message.components(separatedBy: "\n\n")
        XCTAssertEqual(paragraphs.first, dryRun.joined(separator: "\n"))
        XCTAssertEqual(paragraphs.dropFirst().first, "Timing and text are not touched.")
        XCTAssertEqual(paragraphs.last, "It can be undone.")
        XCTAssertFalse(asked.message.contains("3 cues"), "the track's cue total is nobody's count: \(asked.message)")
        XCTAssertFalse(asked.message.contains("rewritten with the ticked settings"), asked.message)

        XCTAssertNotNil(model.reformatSubtitles(asked.reformat, sourceIDs: asked.sourceIDs,
                                                confirmed: asked.confirmed))
        let name = try XCTUnwrap(store.project.subtitleSource(id)?.name)
        XCTAssertEqual(model.message, "“\(name)” reformatted.")
    }

    // MARK: A reel taken over

    /// The take-over is worded from the subtitles it concerns. A single-reel
    /// import is "the subtitle file itself", and loses Update DCP — which is
    /// said only because a package was opened.
    func testTheTakeOverOfAnImportedFileIsSaidWithWhatItCosts() throws {
        let model = try importedModel(reels: 1)
        let store = try XCTUnwrap(model.store)
        let id = try XCTUnwrap(store.project.subtitleSources.first?.id)
        let name = try XCTUnwrap(store.project.subtitleSource(id)?.name)
        XCTAssertNotNil(store.project.sourcePackagePath, "the premise: a package was opened")
        model.selectedBinItemID = id
        model.subtitleReformatDraft.reformat = restyle

        let (view, c) = try form(model)
        XCTAssertEqual(view.headerNotes(c),
                       ["Carried as the subtitle file itself. Reformatting makes AlphaDCP write it again from its cues. Update DCP is then no longer offered."])
        let asked = try XCTUnwrap(view.pendingReformat(c))
        XCTAssertTrue(asked.takesOverAFile)
        XCTAssertTrue(asked.message.contains(
            "AlphaDCP will write “\(name)” again from its cues instead of carrying its file as it is. Only what AlphaDCP reads is written back: text, timing, position, italics, bold, underline and colours — not fades, 3D depth, ruby or the file's own font. Update DCP will no longer be offered. The package you opened is not changed."),
                      asked.message)
    }

    /// A subtitle file placed on a reel from the Assets is carried the same
    /// way in a project that never opened a package. "The imported package's
    /// own file", "Update DCP is no longer offered" and "The package you
    /// opened is not changed" were all said there, about a package that does
    /// not exist and a command that was never offered.
    func testATakeOverInAProjectWithoutAPackageDoesNotSpeakOfOne() throws {
        let imported = try importedModel(reels: 1)
        let importedStore = try XCTUnwrap(imported.store)
        var project = importedStore.project
        project.sourcePackagePath = nil
        let model = AlphaDCPModel()
        model.store = DCPProjectStore(project: project, tracks: importedStore.allTracks())
        let id = try XCTUnwrap(project.subtitleSources.first?.id)
        XCTAssertNotNil(model.reformatTarget(for: id)?.slotToTakeOver, "the premise: the reel ships the file")
        model.selectedBinItemID = id
        model.subtitleReformatDraft.reformat = restyle

        let (view, c) = try form(model)
        XCTAssertEqual(view.headerNotes(c),
                       ["Carried as the subtitle file itself. Reformatting makes AlphaDCP write it again from its cues."])
        let asked = try XCTUnwrap(view.pendingReformat(c))
        XCTAssertTrue(asked.takesOverAFile)
        XCTAssertTrue(asked.message.contains("again from its cues instead of carrying its file as it is."), asked.message)
        XCTAssertFalse(asked.message.contains("Update DCP"), asked.message)
        XCTAssertFalse(asked.message.lowercased().contains("package"), asked.message)
    }

    /// With "All tracks of this CPL" the reels taken over can be the
    /// siblings', and several. A singular "this subtitle… it" under the
    /// target's name was then about the wrong subtitle, and under "Reformat 3
    /// subtitle tracks?" said neither which nor how many: the header names
    /// them, the dialog counts them.
    func testSeveralTakeOversAreNamedInTheHeaderAndCountedInTheQuestion() throws {
        let model = try importedModel(reels: 3)
        let store = try XCTUnwrap(model.store)
        let ids = try sourcesInReelOrder(store)
        let names = try ids.map { try XCTUnwrap(store.project.subtitleSource($0)?.name) }
        let draft = model.subtitleReformatDraft
        model.selectedBinItemID = ids[0]
        draft.scope = .composition
        draft.reformat = restyle

        // One sibling's reel ships its file; the target's is written from its cues.
        try shipTheFile(onReels: [1], of: store, ids)
        var (view, c) = try form(model)
        XCTAssertEqual(c.scopeIDs.count, 3, "the premise: the three reels are still one subtitle")
        XCTAssertNil(c.target.slotToTakeOver)
        XCTAssertEqual(view.headerNotes(c),
                       ["“\(names[1])” is carried as the subtitle file itself. Reformatting makes AlphaDCP write it again from its cues. Update DCP is then no longer offered."])
        var asked = try XCTUnwrap(view.pendingReformat(c))
        XCTAssertEqual(asked.title, "Reformat 3 subtitle tracks?")
        XCTAssertTrue(asked.message.contains("AlphaDCP will write “\(names[1])” again from its cues instead of carrying its file as it is."),
                      asked.message)

        // Two of them.
        try shipTheFile(onReels: [2], of: store, ids)
        (view, c) = try form(model)
        XCTAssertEqual(view.headerNotes(c),
                       ["Carried as the subtitle files themselves: “\(names[1])”, “\(names[2])”. Reformatting makes AlphaDCP write them again from their cues. Update DCP is then no longer offered."])
        asked = try XCTUnwrap(view.pendingReformat(c))
        XCTAssertTrue(asked.message.contains("AlphaDCP will write 2 of these subtitles again from their cues instead of carrying their files as they are."),
                      asked.message)
        XCTAssertEqual(model.reformatSubtitles(asked.reformat, sourceIDs: asked.sourceIDs,
                                               confirmed: asked.confirmed)?.slotsTakenOver, 2,
                       "and that is what the apply does")

        // With the narrow scope the siblings' reels are not concerned at all.
        model.undo()
        draft.scope = .track
        draft.reformat = restyle
        (view, c) = try form(model)
        XCTAssertEqual(view.headerNotes(c), [])
        XCTAssertFalse(try XCTUnwrap(view.pendingReformat(c)).takesOverAFile)
    }

    // MARK: The other CPLs, said

    /// After Duplicate CPL the variant and the original carry the same
    /// subtitles, and there is one track per subtitle: a position changed "in
    /// this CPL" is changed in both. Nothing on screen named the other one —
    /// not the header, not the dialog — so the original left with a position
    /// nobody chose for it. Both name it now, in the same words, for the
    /// narrow scope as for the wide one.
    func testACPLThatAlsoCarriesTheSubtitlesIsNamedBeforeAndInTheQuestion() throws {
        let model = try importedModel(reels: 3)
        let store = try XCTUnwrap(model.store)
        let ids = try sourcesInReelOrder(store)
        let original = store.project.compositions[0]
        let draft = model.subtitleReformatDraft
        model.selectedBinItemID = ids[0]
        draft.reformat = restyle

        var (view, c) = try form(model)
        XCTAssertEqual(view.headerNotes(c), [], "one CPL: nothing to add")
        XCTAssertFalse(try XCTUnwrap(view.pendingReformat(c)).message.contains("Also carried"))

        model.duplicateComposition(original.uuid)
        let copy = try XCTUnwrap(store.project.compositions.first { $0.uuid != original.uuid })
        model.selectedCompositionID = original.uuid
        let sentence = "Also carried by the CPL “\(copy.title)”: a reformat made here applies there too."
        for scope in [SubtitleReformatDraft.Scope.track, .composition] {
            draft.scope = scope
            (view, c) = try form(model)
            XCTAssertEqual(view.headerNotes(c), [sentence], "\(scope)")
            let paragraphs = try XCTUnwrap(view.pendingReformat(c)).message.components(separatedBy: "\n\n")
            XCTAssertEqual(paragraphs.suffix(2), [sentence, "It can be undone."], "\(scope)")
        }

        // Several are listed, each in quotes: a CPL title has commas of its
        // own. The marks are a catalog key, one name at a time, so each
        // language quotes a list the way it quotes a single name.
        XCTAssertEqual(SubtitleReformatView.alsoCarried(by: ["Film OV", "Film VF"]),
                       "Also carried by the CPLs “Film OV”, “Film VF”: a reformat made here applies there too.")
        XCTAssertEqual(SubtitleReformatView.quotedList(["Film, OV", "Film VF"]), "“Film, OV”, “Film VF”")
        XCTAssertNil(SubtitleReformatView.alsoCarried(by: []))
    }

    // MARK: A subtitle that is left alone, shown

    /// The wide scope outlives a change of target. On a target that may not
    /// be reformatted it made the form survey the OTHER reels — the blocked
    /// one is dropped from the tracks, its siblings are not — so a reel at
    /// size 37 showed its siblings' size under its own name, and the picker,
    /// disabled for a blocked target, could not be narrowed. A blocked target
    /// is a read-out of itself; the choice comes back with the next subtitle
    /// that can be reformatted.
    func testABlockedSubtitleShowsItsOwnValuesNotItsSiblings() throws {
        let model = try importedModel(reels: 3)
        let store = try XCTUnwrap(model.store)
        let ids = try sourcesInReelOrder(store)
        let draft = model.subtitleReformatDraft
        var onlySize = SubtitleReformat()
        onlySize.fontSize = 37
        XCTAssertNotNil(model.reformatSubtitles(onlySize, sourceIDs: [ids[1]]))
        store.setHandoffLink(sourceID: ids[1],
                             archive: URL(fileURLWithPath: "/tmp/reformat-readout.alphasub"))
        draft.scope = .composition

        model.selectedBinItemID = ids[1]
        var (view, c) = try form(model)
        XCTAssertEqual(c.target.blocker, .linkedToAlphaSub)
        XCTAssertEqual(c.scope, .track)
        XCTAssertEqual(c.scopeIDs, [ids[1]])
        XCTAssertEqual(c.survey.size, .stated("37"), "its own size, under its own name")
        XCTAssertEqual(c.survey.trackCount, 1)
        XCTAssertEqual(view.footerState(c), .blocked)
        XCTAssertEqual(view.headerNotes(c), [])

        // Its sibling can be reformatted: the scope the operator chose is back.
        model.selectedBinItemID = ids[0]
        (view, c) = try form(model)
        XCTAssertEqual(draft.scope, .composition, "never written back")
        XCTAssertEqual(c.scope, .composition)
        XCTAssertEqual(c.scopeIDs, [ids[0], ids[1], ids[2]])
        XCTAssertEqual(c.skipped, 1)
        XCTAssertNotEqual(c.survey.size, .stated("37"), "the blocked reel is not surveyed with the others")
    }

    // MARK: After the act, on a track that did not change

    /// "All 3 tracks", the track in the header already at the size imposed:
    /// the other two are rewritten, every tick is cleared — and the footer
    /// under the first went straight to "No setting is ticked yet.", because
    /// "Reformatted" was kept for the tracks that changed. It is about the
    /// press of the button, and that press was aimed at this track too.
    func testTheReformattedLineShowsOnATrackTheReformatWasAimedAtAndLeftAsItWas() throws {
        let model = try importedModel(reels: 3)
        let store = try XCTUnwrap(model.store)
        let ids = try sourcesInReelOrder(store)
        let draft = model.subtitleReformatDraft
        var onlySize = SubtitleReformat()
        onlySize.fontSize = 37
        XCTAssertNotNil(model.reformatSubtitles(onlySize, sourceIDs: [ids[0]]), "reel 1 already has the size")
        model.selectedBinItemID = ids[0]
        draft.scope = .composition
        draft.reformat = onlySize

        let outcome = try XCTUnwrap(model.reformatSubtitles(onlySize, sourceIDs: ids))

        XCTAssertEqual(outcome.tracksChanged, 2)
        XCTAssertTrue(draft.showsOutcome(for: ids[0], revision: store.contentRevision))
        let (view, c) = try form(model)
        XCTAssertEqual(view.footerState(c), .justReformatted)

        // A subtitle the press was not aimed at still says nothing happened to it.
        XCTAssertFalse(draft.showsOutcome(for: UUID(), revision: store.contentRevision))
        model.undo()
        XCTAssertFalse(draft.showsOutcome(for: ids[0], revision: store.contentRevision))
    }

    // MARK: Controls that stay while they are in force

    /// The ticks outlive a change of target and of standard. A box that is
    /// hidden while its value is set is a setting in force with nothing on
    /// screen to untick: "Also move the cues placed elsewhere", ticked on one
    /// subtitle, was hidden on a subtitle with no cue at the bottom — exactly
    /// where it brings every cue down — and Aspect, ticked under SMPTE, was
    /// hidden in an InterOp project whose exporter still writes it.
    ///
    /// The box was then kept for as long as it was ticked, and still hidden
    /// otherwise on a subtitle with no band: only top titles, or the rows of
    /// an EBU STL import. Every cue is "elsewhere" there and the box is the
    /// one thing that moves them, so such a subtitle could not be moved from
    /// the tab at all unless the box had been ticked on another one first. It
    /// is offered wherever there is a cue elsewhere, band or not.
    func testAControlStaysOnScreenForAsLongAsItsValueIsSet() throws {
        var top = cueTrack()
        for index in top.subtitles.indices {
            top.subtitles[index].verticalPosition = .safeArea(.top)
            top.subtitles[index].useCustomPosition = true
        }
        let noBand = SubtitleReformat.survey(of: [top])
        XCTAssertNil(noBand.bandPosition, "the premise: no cue is placed from the bottom")
        XCTAssertEqual(noBand.cuesElsewhere, 2)
        var mixed = cueTrack()
        mixed.subtitles[1].verticalPosition = .safeArea(.top)
        mixed.subtitles[1].useCustomPosition = true
        let banded = SubtitleReformat.survey(of: [mixed])
        XCTAssertNotNil(banded.bandPosition)
        XCTAssertEqual(banded.cuesElsewhere, 1)
        let uniform = SubtitleReformat.survey(of: [cueTrack()])
        XCTAssertEqual(uniform.cuesElsewhere, 0)

        var flagged = SubtitleReformat()
        flagged.verticalPosition = 12
        flagged.movesCuesPlacedElsewhereVertically = true
        flagged.movesCuesPlacedElsewhereHorizontally = true
        let plain = SubtitleReformat()

        XCTAssertTrue(SubtitleReformatView.offersAlsoMoveVertically(noBand),
                      "no band: the box is the only way to move these cues, ticked already or not")
        XCTAssertTrue(SubtitleReformatView.offersAlsoMoveVertically(banded))
        XCTAssertFalse(SubtitleReformatView.offersAlsoMoveVertically(uniform),
                       "no cue elsewhere: the flag has nothing to reach")
        // A track of teletext rows, as an EBU STL import is, has no band either.
        var rows = cueTrack()
        for index in rows.subtitles.indices {
            rows.subtitles[index].verticalPosition = .row(20)
            rows.subtitles[index].useCustomPosition = true
        }
        let stl = SubtitleReformat.survey(of: [rows])
        XCTAssertNil(stl.bandPosition)
        XCTAssertTrue(SubtitleReformatView.offersAlsoMoveVertically(stl))
        // The premise of the first line: on that track the flag is what moves the cues.
        XCTAssertGreaterThan(flagged.impact(on: [top]).cuesMovedVertically, 0)
        var unflagged = flagged
        unflagged.movesCuesPlacedElsewhereVertically = false
        XCTAssertEqual(unflagged.impact(on: [top]).cuesMovedVertically, 0)

        // The horizontal box, on the same rule: no placement most cues share
        // is no reason to hide what reaches them.
        var scattered = SubtitleReformat.Survey()
        scattered.cuesPlacedOtherwise = 2
        XCTAssertTrue(SubtitleReformatView.offersAlsoMoveHorizontally(scattered))
        scattered.majorityPlacement = .init(anchor: .center)
        XCTAssertTrue(SubtitleReformatView.offersAlsoMoveHorizontally(scattered))
        XCTAssertFalse(SubtitleReformatView.offersAlsoMoveHorizontally(SubtitleReformat.Survey()))

        var aspect = SubtitleReformat()
        aspect.aspectAdjust = 0.9
        XCTAssertTrue(SubtitleReformatView.offersAspect(isSMPTE: true, reformat: plain))
        XCTAssertFalse(SubtitleReformatView.offersAspect(isSMPTE: false, reformat: plain))
        XCTAssertTrue(SubtitleReformatView.offersAspect(isSMPTE: false, reformat: aspect))
    }

    // MARK: A ticked position that reaches no cue

    /// A subtitle of top titles has no band. Its Vertical row can be ticked,
    /// and without "Also move the cues placed elsewhere" it addresses no cue:
    /// the dry run changes nothing. The footer then said "These subtitles
    /// already have these settings." — of titles at the top of the picture,
    /// about a height of 12 % from the bottom — and the button was off with
    /// no word of what would turn it on. That state has its own line, which
    /// names the box; ticking the box is what makes the footer a dry run.
    func testATickedPositionThatReachesNoCueSaysSoAndNamesTheBox() throws {
        let model = try importedModel(reels: 3)
        let store = try XCTUnwrap(model.store)
        let id = try sourcesInReelOrder(store)[0]
        var titles = try XCTUnwrap(store.track(for: id))
        titles.subtitles = [cue("Un titre en haut", from: 0, to: 2), cue("Un autre", from: 3, to: 5)]
        for index in titles.subtitles.indices {
            titles.subtitles[index].verticalPosition = .safeArea(.top)
            titles.subtitles[index].useCustomPosition = true
        }
        store.updateTrack(titles)
        model.selectedBinItemID = id
        let draft = model.subtitleReformatDraft
        draft.reformat.verticalPosition = 12

        var (view, c) = try form(model)
        XCTAssertNil(c.survey.bandPosition, "the premise: no cue is placed from the bottom")
        XCTAssertTrue(c.impact.changesNothing, "the premise: the ticked row addresses no cue")
        XCTAssertTrue(SubtitleReformatView.offersAlsoMoveVertically(c.survey), "the box the line names is on screen")
        XCTAssertEqual(view.footerState(c), .reachesNoCue)
        XCTAssertEqual(SubtitleReformatView.footerLines(.reachesNoCue),
                       ["No cue is placed where these settings apply. Tick “Also move…” to move the cues placed elsewhere."])

        // The box ticked: the titles are addressed, and the footer says so.
        draft.reformat.movesCuesPlacedElsewhereVertically = true
        (view, c) = try form(model)
        XCTAssertEqual(view.footerState(c), .changes(["Vertical position: 2 cues move to 12%"]))

        // "Already" stays for what it is true of: a row ticked with the value
        // the cues have, on a subtitle whose cues it does address.
        let other = try sourcesInReelOrder(store)[1]
        model.selectedBinItemID = other
        draft.reformat = try whatItAlreadyHas(store, [other])
        (view, c) = try form(model)
        XCTAssertEqual(view.footerState(c), .alreadyApplies)

        // The rule itself, for the two positions.
        var noBand = SubtitleReformat.Survey(cueCount: 2, cuesElsewhere: 2,
                                             majorityPlacement: .init(anchor: .center),
                                             cuesOnMajorityPlacement: 2)
        var reformat = SubtitleReformat()
        XCTAssertFalse(SubtitleReformatView.reachesNoCue(noBand, reformat: reformat), "nothing ticked")
        reformat.horizontal = .init(anchor: .left, offset: 5)
        XCTAssertFalse(SubtitleReformatView.reachesNoCue(noBand, reformat: reformat),
                       "the ticked row has a majority to act on")
        reformat.verticalPosition = 12
        XCTAssertTrue(SubtitleReformatView.reachesNoCue(noBand, reformat: reformat))
        reformat.movesCuesPlacedElsewhereVertically = true
        XCTAssertFalse(SubtitleReformatView.reachesNoCue(noBand, reformat: reformat))
        noBand.majorityPlacement = nil
        noBand.cuesOnMajorityPlacement = 0
        noBand.cuesPlacedOtherwise = 2
        XCTAssertTrue(SubtitleReformatView.reachesNoCue(noBand, reformat: reformat),
                      "no placement most cues share, and the horizontal box is not ticked")
        reformat.movesCuesPlacedElsewhereHorizontally = true
        XCTAssertFalse(SubtitleReformatView.reachesNoCue(noBand, reformat: reformat))
    }

    /// The footer's line for a form with nothing ticked is this tab's own
    /// sentence. It shared "Nothing is ticked yet." with the KDM page, whose
    /// Italian reads "selezionato" where every other line of this tab says
    /// "spuntato" — and here a subtitle is also selected.
    func testTheFooterOfAnUntickedFormIsTheTabsOwnSentence() {
        XCTAssertEqual(SubtitleReformatView.footerLines(.nothingTicked), ["No setting is ticked yet."])
        XCTAssertEqual(SubtitleReformatView.footerLines(.blocked), [])
        XCTAssertEqual(SubtitleReformatView.footerLines(.changes(["a", "b"])), ["a", "b"])
    }

    // MARK: A position copied from a cue

    /// "Use the Cue at the Playhead" fills the unticked rows with one cue's
    /// place. That value stayed for whatever subtitle was selected next: an
    /// unticked Vertical row showed 14 under a caption reading "… cues at
    /// 8%", ticking it imposed another subtitle's cue position, and
    /// unticking came back to 14 for good. A seed belongs to the subtitles it
    /// was copied among, and goes when its row is unticked.
    func testAPositionCopiedFromACueIsOnlyOfferedForTheSubtitlesItWasCopiedAmong() {
        let draft = SubtitleReformatDraft()
        let a = UUID(), b = UUID()
        let left = SubtitleReformat.HorizontalPlacement(anchor: .left, offset: 10)

        draft.seed(vertical: 14, horizontal: left, for: [a])
        XCTAssertEqual(draft.seededVertical(for: [a]), 14)
        XCTAssertEqual(draft.seededHorizontal(for: [a]), left)
        XCTAssertNil(draft.seededVertical(for: [b]), "another subtitle shows what it has")
        XCTAssertNil(draft.seededHorizontal(for: [b]))
        XCTAssertNil(draft.seededVertical(for: [a, b]), "and so does the wide scope")

        // A second cue of the same subtitle with only a height to give keeps
        // the placement already copied…
        draft.seed(vertical: 9, horizontal: nil, for: [a])
        XCTAssertEqual(draft.seededVertical(for: [a]), 9)
        XCTAssertEqual(draft.seededHorizontal(for: [a]), left)
        // …but on another subtitle the placement copied among A does not
        // come back to life beside B's height.
        draft.seed(vertical: 11, horizontal: nil, for: [b])
        XCTAssertEqual(draft.seededVertical(for: [b]), 11)
        XCTAssertNil(draft.seededHorizontal(for: [b]))
        XCTAssertNil(draft.seededVertical(for: [a]))

        // Unticking the row is the way back to the survey.
        draft.dropSeededVertical()
        XCTAssertNil(draft.seededVertical(for: [b]))
        draft.seed(vertical: nil, horizontal: left, for: [b])
        draft.dropSeededHorizontal()
        XCTAssertNil(draft.seededHorizontal(for: [b]))
    }

    // MARK: Captions

    /// In an InterOp project the outline section says "Not written into an
    /// InterOp package." — true, the exporter writes no Effect there — while
    /// its three rows said "Not stated — exported as Outline", quoting the
    /// SMPTE exporter's fallback. A row that is not exported does not say
    /// what it is exported as.
    func testARowThatIsNotExportedDoesNotQuoteAnExportedValue() throws {
        let view = SubtitleReformatView(model: AlphaDCPModel())
        let effect = DCPSubtitleStyle.Key.effect
        XCTAssertEqual(view.caption(.notStated(exportedAs: "border"), key: effect),
                       "Not stated — exported as Outline")
        XCTAssertEqual(view.caption(.notStated(exportedAs: "border"), key: effect, exported: false),
                       "Not stated")
        XCTAssertEqual(view.caption(.differs(["border"]), key: effect, exported: false),
                       "Stated on some tracks only: Outline")
        XCTAssertEqual(view.caption(.stated("shadow"), key: effect, exported: false), "Now Shadow")

        // And the flag the three rows pass is the project's standard.
        for (standard, isSMPTE) in [(DCPStandard.smpte, true), (.interop, false)] {
            let model = try importedModel(reels: 1, standard: standard)
            model.selectedBinItemID = model.store?.project.subtitleSources.first?.id
            XCTAssertEqual(try form(model).c.isSMPTE, isSMPTE, "\(standard)")
        }
    }

    /// One reel states size 40 and another states nothing: the Kit reports
    /// "differs" with the single value 40, because the exporter writes 40 for
    /// both. "Differs between tracks: 40" listed one value for a look that is
    /// the same everywhere.
    func testAValueStatedOnSomeTracksOnlyIsNotSaidToDiffer() {
        let view = SubtitleReformatView(model: AlphaDCPModel())
        let size = DCPSubtitleStyle.Key.size
        var stated = cueTrack(), silent = cueTrack()
        stated.metadata[size] = "40"
        silent.metadata[size] = nil
        let state = SubtitleReformat.survey(of: [stated, silent]).size
        XCTAssertEqual(state, .differs(["40"]), "the premise")

        XCTAssertEqual(view.caption(state, key: size), "Stated on some tracks only — all exported as 40")
        XCTAssertEqual(view.caption(.differs(["40", "42"]), key: size), "Differs between tracks: 40, 42")
    }

    // MARK: One of something

    /// Counts are text with separate keys for one, as everywhere else in the
    /// tab. Two had none: a single forced title at the top gave "Dont 1
    /// placés…" in French, and a track of one cue "FR · 1 cues".
    func testOneOfSomethingHasItsOwnWording() throws {
        XCTAssertEqual(SubtitleReformatView.includesTopOrCentre(1),
                       "This includes 1 placed at the top or the centre of the picture, which would be brought down.")
        XCTAssertEqual(SubtitleReformatView.includesTopOrCentre(3),
                       "This includes 3 placed at the top or the centre of the picture, which would be brought down.")

        let model = try importedModel(reels: 1)
        let store = try XCTUnwrap(model.store)
        let source = try XCTUnwrap(store.project.subtitleSources.first)
        let view = SubtitleReformatView(model: model)
        XCTAssertTrue(view.detail(of: source, in: store).hasPrefix("FR · 2 cues"), view.detail(of: source, in: store))
        var single = try XCTUnwrap(store.track(for: source.id))
        single.subtitles.removeLast()
        store.updateTrack(single)
        let detail = view.detail(of: try XCTUnwrap(store.project.subtitleSource(source.id)), in: store)
        XCTAssertTrue(detail.hasPrefix("FR · 1 cue"), detail)
        XCTAssertFalse(detail.contains("1 cues"), detail)
    }

    /// "Left 10%" is a catalog key of two arguments — the sign folded into
    /// the number — so that a language which writes "10 %" can.
    func testAPlacementIsNamedWithItsOffset() {
        XCTAssertEqual(SubtitleReformatView.describe(.init(anchor: .center)), "Center")
        XCTAssertEqual(SubtitleReformatView.describe(.init(anchor: .left, offset: 10)), "Left 10%")
        XCTAssertEqual(SubtitleReformatView.describe(.init(anchor: .center, offset: 5)), "Center +5%")
        XCTAssertEqual(SubtitleReformatView.describe(.init(anchor: .center, offset: -2.5)), "Center -2.5%")
    }

    // MARK: The track the Subtitles tab shows

    /// Opening the project that is already open — Open Recent, to discard
    /// edits — replaces the store with the same subtitles. The Subtitles tab
    /// then has nothing to prompt it to pick a track again (same sources,
    /// same playhead), so clearing the track it was showing left its table on
    /// "No Cues" for a track that has them. The id is only dropped when the
    /// new project does not have that track.
    func testReopeningTheOpenProjectKeepsTheTrackTheSubtitlesTabShows() throws {
        let model = try importedModel(reels: 3)
        let store = try XCTUnwrap(model.store)
        let shown = try sourcesInReelOrder(store)[1]
        model.inspectedSubtitleSourceID = shown
        model.subtitleReformatDraft.reformat = restyle

        model.store = DCPProjectStore(project: store.project, tracks: store.allTracks())

        XCTAssertEqual(model.inspectedSubtitleSourceID, shown)
        XCTAssertTrue(model.subtitleReformatDraft.reformat.isEmpty, "the ticks are still the previous project's")

        // The same project without that track: it is not there to be shown.
        var without = store.project
        without.subtitleSources.removeAll { $0.id == shown }
        model.store = DCPProjectStore(project: without, tracks: store.allTracks())
        XCTAssertNil(model.inspectedSubtitleSourceID)
    }

    // MARK: The tab chips

    /// Reformat is the inspector's fifth tab, and at the pane's ordinary
    /// 320 pt five chips do not fit. The row was made to scroll, with nothing
    /// to say so: Markers was off the edge, the cut could fall exactly between
    /// two chips, and a wheel mouse cannot scroll sideways — a tab that was
    /// there before Reformat had no way in. A row that scrolls now ends in a
    /// menu of every tab; a row that fits is as it always was, with no menu.
    ///
    /// What is pinned is that the menu is there exactly when the chips do not
    /// fit. Its items are built by SwiftUI when it opens, which a test cannot
    /// do without putting a menu on the desktop; they are made from the same
    /// `PaneTab` values as the chips, which is why the bar takes those.
    func testARowOfChipsThatDoesNotFitEndsInAMenuOfEveryTab() throws {
        func menus(_ titles: [String], width: CGFloat) -> Int {
            let bar = PaneTabBar(tabs: titles.map { title in
                PaneTab(title: title, isSelected: title == titles[0]) {}
            }) {
                DetachButton(isDetached: false) {}
                PaneCollapseButton(edge: .trailing, isCollapsed: false,
                                   title: "Inspector", titleText: "Inspector") {}
            }
            let host = NSHostingView(rootView: bar.frame(width: width, height: 40))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 40),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.4))
            defer { window.close() }
            func count(in view: NSView) -> Int {
                (view is NSPopUpButton ? 1 : 0) + view.subviews.reduce(0) { $0 + count(in: $1) }
            }
            return count(in: host)
        }
        let five = ["Metadata", "Subtitles", "Reformat", "Inspect", "Markers"]
        let four = ["Metadata", "Subtitles", "Inspect", "Markers"]

        XCTAssertEqual(menus(five, width: 560), 0, "the chips fit: the row is as it was")
        XCTAssertEqual(menus(four, width: 460), 0)
        XCTAssertEqual(menus(five, width: 320), 1, "the pane's ordinary width: Markers is off the edge")
        XCTAssertEqual(menus(five, width: 280), 1)
        XCTAssertEqual(menus(four, width: 280), 1, "a project with no Reformat tab is served too")
    }
}
