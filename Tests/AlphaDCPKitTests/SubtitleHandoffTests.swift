import XCTest
import AlphaSubCore
import AlphaSubDCPRead
import AlphaSubDCPNaming
import AlphaSubProjectIO
@testable import AlphaDCPKit

// MARK: - The round trip to AlphaSUB and back
//
// AlphaDCP can say a spot is thirteen frames long; it cannot fix it. Fixing it
// means the subtitle editor, so a finding has to lead somewhere. These tests
// cover the part that can silently break: the track's identity across the
// hand-off, and the change detection that decides whether a save is worth
// pushing back into the project.

final class SubtitleHandoffTests: XCTestCase {

    private func cue(_ start: Int, _ end: Int, _ text: String) -> Subtitle {
        Subtitle(startTime: Timecode(totalFrames: Int64(start), frameRate: .fps24),
                 endTime: Timecode(totalFrames: Int64(end), frameRate: .fps24),
                 textBlocks: [TextBlock(plainText: text)])
    }

    private func track(_ id: UUID = UUID(), cues: [Subtitle]? = nil) -> Track {
        var t = Track(id: id, name: "FR", language: LanguageCode("fr"))
        t.frameRate = .fps24
        t.subtitles = cues ?? [cue(0, 48, "Bonjour"), cue(60, 108, "Au revoir")]
        return t
    }

    // MARK: Identity

    /// The track id is how a correction finds its way home. An archive that
    /// came back with a regenerated id would be an orphan, and the update
    /// would silently do nothing — the worst possible outcome, because the
    /// operator sees a save succeed in one app and no change in the other.
    func testTheTrackKeepsItsIdAcrossTheRoundTrip() throws {
        let id = UUID()
        let url = try SubtitleHandoff.write(track: track(id), sourceID: id)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }

        let back = try XCTUnwrap(SubtitleHandoff.readBack(from: url, sourceID: id))
        XCTAssertEqual(back.id, id)
        XCTAssertEqual(back.subtitles.count, 2)
        XCTAssertEqual(back.subtitles.first?.plainText, "Bonjour")
    }

    /// A track whose own id differs from the source id — possible after an
    /// import that reminted ids — still goes out under the source id.
    func testAMismatchedTrackIsRehomedOnWrite() throws {
        let sourceID = UUID()
        let url = try SubtitleHandoff.write(track: track(UUID()), sourceID: sourceID)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }

        XCTAssertEqual(try SubtitleHandoff.readBack(from: url, sourceID: sourceID)?.id,
                       sourceID)
    }

    /// Cue timings must survive byte for byte: this path exists to FIX
    /// timings, so a round trip that nudged them would be worse than useless.
    func testTimingsSurviveExactly() throws {
        let id = UUID()
        let cues = [cue(0, 14, "short"), cue(15, 200, "long")]
        let url = try SubtitleHandoff.write(track: track(id, cues: cues), sourceID: id)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }

        let back = try XCTUnwrap(SubtitleHandoff.readBack(from: url, sourceID: id))
        XCTAssertEqual(back.subtitles.map(\.startTime.totalFrames), [0, 15])
        XCTAssertEqual(back.subtitles.map(\.endTime.totalFrames), [14, 200])
        XCTAssertEqual(back.subtitles.first?.startTime.frameRate, .fps24)
    }

    /// The DCP appearance keys ride in `Track.metadata`. Losing them would
    /// change the font, size or colour of the rendered subtitle on the way
    /// back — a silent alteration of a delivered asset.
    func testDCPMetadataSurvives() throws {
        let id = UUID()
        var t = track(id)
        t.metadata["dcp_font_size"] = "42"
        t.metadata["dcp_font_effectColor"] = "FF000000"
        let url = try SubtitleHandoff.write(track: t, sourceID: id)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }

        let back = try XCTUnwrap(SubtitleHandoff.readBack(from: url, sourceID: id))
        XCTAssertEqual(back.metadata["dcp_font_size"], "42")
        XCTAssertEqual(back.metadata["dcp_font_effectColor"], "FF000000")
    }

    // MARK: Refusals

    func testATrackWithNoCuesIsRefused() {
        let id = UUID()
        XCTAssertThrowsError(try SubtitleHandoff.write(track: track(id, cues: []),
                                                       sourceID: id))
    }

    // MARK: The whole package in one document
    //
    // Handing the sources over one at a time opened a window per reel, and
    // opening the DCP itself in AlphaSUB has no way home — it saves an
    // AlphaSUB project and AlphaDCP never hears about it. So a package goes
    // over as ONE document holding every track, each still carrying its
    // source's id, and each save comes back through the same read-back.

    func testEveryTrackComesBackToItsOwnSource() throws {
        let ids = [UUID(), UUID(), UUID()]
        let tracks = ids.enumerated().map { index, id -> (track: Track, sourceID: UUID) in
            var t = track(id)
            t.subtitles = [cue(index * 100, index * 100 + 48, "reel \(index + 1)")]
            return (t, id)
        }
        let url = SubtitleHandoff.fileURL(forProject: UUID(), name: "Feature")
        try SubtitleHandoff.write(tracks: tracks, to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }

        for (index, id) in ids.enumerated() {
            let back = try XCTUnwrap(SubtitleHandoff.readBack(from: url, sourceID: id),
                                     "source \(index + 1) did not come back")
            XCTAssertEqual(back.id, id)
            XCTAssertEqual(back.subtitles.first?.plainText, "reel \(index + 1)",
                           "reel \(index + 1) got another reel's cues")
        }
    }

    /// The hazard this file exists to prevent. A single-track archive may fall
    /// back to "the only track there is" when the id was reminted — but in a
    /// package handoff that same fallback would hand reel 1's cues to a source
    /// that is not in the file at all, silently replacing a whole reel.
    func testAnUnknownSourceGetsNothingFromAMultiTrackArchive() throws {
        let ids = [UUID(), UUID()]
        let url = SubtitleHandoff.fileURL(forProject: UUID(), name: "Feature")
        try SubtitleHandoff.write(tracks: ids.map { (track($0), $0) }, to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }

        XCTAssertNil(try SubtitleHandoff.readBack(from: url, sourceID: UUID()),
                     "an id that is not in the archive must come back empty-handed")
    }

    /// …while the single-track fallback still works, because an id reminted by
    /// an import is a real case and the only track there is unambiguous.
    func testASingleTrackArchiveStillRehomesByPosition() throws {
        let id = UUID()
        let url = try SubtitleHandoff.write(track: track(UUID()), sourceID: id)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let back = try XCTUnwrap(SubtitleHandoff.readBack(from: url, sourceID: id))
        XCTAssertEqual(back.id, id)
    }

    func testEmptyTracksAreLeftOutRatherThanFailingTheWholeHandoff() throws {
        let withCues = UUID(), without = UUID()
        var empty = track(without)
        empty.subtitles = []
        let url = SubtitleHandoff.fileURL(forProject: UUID(), name: "Feature")
        try SubtitleHandoff.write(tracks: [(track(withCues), withCues), (empty, without)], to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }

        XCTAssertNotNil(try SubtitleHandoff.readBack(from: url, sourceID: withCues))
        XCTAssertNil(try SubtitleHandoff.readBack(from: url, sourceID: without))
    }

    func testAHandoffOfNothingButEmptyTracksIsRefused() {
        var empty = track()
        empty.subtitles = []
        XCTAssertThrowsError(try SubtitleHandoff.write(
            tracks: [(empty, empty.id)],
            to: SubtitleHandoff.fileURL(forProject: UUID(), name: "Feature")))
    }

    /// One document per project, so re-opening reuses it instead of piling up
    /// copies — and AlphaSUB's recent-projects list keeps meaning something.
    func testThePackageFileNameIsStablePerProject() {
        let id = UUID()
        XCTAssertEqual(SubtitleHandoff.fileURL(forProject: id, name: "Feature"),
                       SubtitleHandoff.fileURL(forProject: id, name: "Feature"))
        XCTAssertNotEqual(SubtitleHandoff.fileURL(forProject: id, name: "Feature"),
                          SubtitleHandoff.fileURL(forProject: UUID(), name: "Feature"))
        // …and distinct from a single-source handoff of the same id.
        XCTAssertNotEqual(SubtitleHandoff.fileURL(forProject: id, name: "Feature"),
                          SubtitleHandoff.fileURL(for: id, name: "Feature"))
    }

    // MARK: File naming

    /// One stable file per source: re-opening the same track must reuse its
    /// document rather than litter the folder with numbered copies.
    func testTheFileNameIsStablePerSource() {
        let id = UUID()
        XCTAssertEqual(SubtitleHandoff.fileURL(for: id, name: "FR"),
                       SubtitleHandoff.fileURL(for: id, name: "FR"))
        XCTAssertNotEqual(SubtitleHandoff.fileURL(for: id, name: "FR"),
                          SubtitleHandoff.fileURL(for: UUID(), name: "FR"))
    }

    /// A track called "EN/FR" is ordinary in a bilingual package, and a slash
    /// in a file name is a path separator.
    func testASlashInTheTrackNameDoesNotCreateADirectory() {
        let url = SubtitleHandoff.fileURL(for: UUID(), name: "EN/FR")
        XCTAssertEqual(url.deletingLastPathComponent(), SubtitleHandoff.directory)
        XCTAssertTrue(url.lastPathComponent.hasPrefix("EN-FR"), url.lastPathComponent)
    }

    func testAnEmptyNameStillProducesAUsableFile() {
        let url = SubtitleHandoff.fileURL(for: UUID(), name: "   ")
        XCTAssertTrue(url.lastPathComponent.hasPrefix("Subtitles"), url.lastPathComponent)
        XCTAssertEqual(url.pathExtension, "alphasub")
    }

    // MARK: Change detection

    /// AlphaSUB rewrites the whole archive on every ⌘S whether the cues moved
    /// or not. Pushing an identical track back through the store would dirty
    /// the document and re-run every finding for nothing.
    func testAnIdenticalTrackIsNotAChange() {
        let id = UUID()
        XCTAssertFalse(SubtitleHandoff.isMeaningfullyDifferent(track(id), from: track(id)))
    }

    func testATimingChangeIsAChange() {
        let id = UUID()
        let fixed = track(id, cues: [cue(0, 48, "Bonjour"), cue(60, 120, "Au revoir")])
        XCTAssertTrue(SubtitleHandoff.isMeaningfullyDifferent(fixed, from: track(id)))
    }

    func testATextChangeIsAChange() {
        let id = UUID()
        let edited = track(id, cues: [cue(0, 48, "Bonsoir"), cue(60, 108, "Au revoir")])
        XCTAssertTrue(SubtitleHandoff.isMeaningfullyDifferent(edited, from: track(id)))
    }

    func testADeletedCueIsAChange() {
        let id = UUID()
        let shorter = track(id, cues: [cue(0, 48, "Bonjour")])
        XCTAssertTrue(SubtitleHandoff.isMeaningfullyDifferent(shorter, from: track(id)))
    }

    func testALanguageChangeIsAChange() {
        let id = UUID()
        var relabelled = track(id)
        relabelled.language = LanguageCode("nl")
        XCTAssertTrue(SubtitleHandoff.isMeaningfullyDifferent(relabelled, from: track(id)))
    }

    /// Nothing to compare against — the first read after opening — counts as a
    /// change, so the project is never left stale because a track was missing.
    func testNoCurrentTrackCountsAsAChange() {
        XCTAssertTrue(SubtitleHandoff.isMeaningfullyDifferent(track(), from: nil))
    }
}

// MARK: - The directory watcher

extension SubtitleHandoffTests {

    /// It watches the DIRECTORY, not the file, because `ProjectArchive.write`
    /// does removeItem + moveItem and replaces the inode on every save. A
    /// watcher holding the file's descriptor would fire once and then go
    /// permanently deaf — appearing to work, then silently stopping.
    /// …and again, and again. "Works once and then it doesn't anymore" is what
    /// a watcher that goes deaf looks like from the outside, and one save is
    /// not enough to catch it: the first ⌘S always arrives.
    func testItKeepsFiringSaveAfterSave() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("handoff-watch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }

        let target = dir.appendingPathComponent("p.alphasub")
        try Data("one".utf8).write(to: target)

        let fired = XCTestExpectation(description: "watcher fires on every save")
        fired.expectedFulfillmentCount = 3
        let watcher = DirectoryWatcher(directory: dir, debounce: 0.05) { fired.fulfill() }
        XCTAssertNotNil(watcher)

        // Three saves, each the unlink + move a real ⌘S performs.
        for round in 1...3 {
            let staged = dir.appendingPathComponent("staged-\(round)")
            try Data("round \(round)".utf8).write(to: staged)
            if FileManager.default.fileExists(atPath: target.path) {
                try FileManager.default.removeItem(at: target)
            }
            try FileManager.default.moveItem(at: staged, to: target)
            Thread.sleep(forTimeInterval: 0.3)   // clear of the debounce window
        }

        wait(for: [fired], timeout: 10)
        withExtendedLifetime(watcher) {}
    }

    func testItStillFiresAfterTheFileIsReplaced() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("handoff-watch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }

        let target = dir.appendingPathComponent("p.alphasub")
        try Data("one".utf8).write(to: target)

        let fired = XCTestExpectation(description: "watcher fires after a replace")
        fired.expectedFulfillmentCount = 1
        let watcher = DirectoryWatcher(directory: dir, debounce: 0.05) { fired.fulfill() }
        XCTAssertNotNil(watcher)

        // Exactly what a save does: unlink, then move a new inode into place.
        let staged = dir.appendingPathComponent("staged")
        try Data("two".utf8).write(to: staged)
        try FileManager.default.removeItem(at: target)
        try FileManager.default.moveItem(at: staged, to: target)

        wait(for: [fired], timeout: 5)
        withExtendedLifetime(watcher) {}
    }

    /// A burst of events from one save must produce one callback, not four —
    /// and the callback must land after the rename, when the path exists.
    func testABurstIsCoalescedIntoOneCallback() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("handoff-burst-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }

        let counter = Counter()
        let watcher = DirectoryWatcher(directory: dir, debounce: 0.3) { counter.bump() }
        XCTAssertNotNil(watcher)

        for i in 0..<5 {
            try Data("x".utf8).write(to: dir.appendingPathComponent("f\(i)"))
        }
        Thread.sleep(forTimeInterval: 1.2)

        XCTAssertEqual(counter.value, 1, "five writes in one burst must coalesce")
        withExtendedLifetime(watcher) {}
    }

    /// A path that is not a directory disables the feature rather than
    /// crashing the app.
    func testAMissingDirectoryYieldsNoWatcher() {
        XCTAssertNil(DirectoryWatcher(
            directory: URL(fileURLWithPath: "/nope-\(UUID().uuidString)")) {})
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func bump() { lock.lock(); count += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}

// MARK: - Handing the picture over with the cues
//
// Correcting a spot's out-time without seeing the shot it runs over is
// guesswork. AlphaSUB can open the whole DCP, so the hand-off carries the reel
// graph and AlphaSUB resumes Grok playback on it.
//
// The mechanism is specific and easy to get wrong: AlphaSUB decides to resume
// DCP playback by testing `featureMetadata["dcp_reel_context"]`. Putting the
// package folder in `mediaReference` instead hands a directory to
// AVFoundation — no picture, no audio, and no error either, because the
// folder exists.

extension SubtitleHandoffTests {

    private func composition(picturePath: String?, title: String = "CPL") -> DCPComposition {
        var picture = DCPAssetRef(uuid: UUID(), kind: .picture, editRateNum: 24,
                                  intrinsicDuration: 240, duration: 240)
        picture.filePath = picturePath
        return DCPComposition(uuid: UUID(), standard: .smpte, title: title,
                              reels: [DCPReel(picture: picture)])
    }

    /// A real MXF on disk, so the presence check has something to find.
    private func stagedEssence() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("handoff-essence-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let mxf = dir.appendingPathComponent("picture.mxf")
        try Data([0, 1, 2]).write(to: mxf)
        return mxf
    }

    func testThePackageRidesAlongUnderTheKeysAlphaSubReads() throws {
        let mxf = try stagedEssence()
        let id = UUID()
        let url = try SubtitleHandoff.write(track: track(id), sourceID: id,
                                            compositions: [composition(picturePath: mxf.path)])
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }

        let document = try ProjectArchive.read(from: url).document
        let metadata = try XCTUnwrap(document.featureMetadata)
        XCTAssertNotNil(metadata[DCPComposition.featureMetadataKey],
                        "the singular key is what AlphaSUB tests to resume DCP playback")
        XCTAssertNotNil(metadata[DCPComposition.featureMetadataSetKey])

        let set = try JSONDecoder().decode([DCPComposition].self,
                                           from: try XCTUnwrap(metadata[DCPComposition.featureMetadataSetKey]))
        XCTAssertEqual(set.first?.reels.first?.picture?.filePath, mxf.path)
    }

    /// The singular key must mirror the FIRST composition, because that is the
    /// one AlphaSUB resumes on — hand over a three-CPL package in the wrong
    /// order and you correct one version's subtitles against another's picture.
    func testTheSingularKeyMirrorsTheFirstComposition() throws {
        let mxf = try stagedEssence()
        let wanted = composition(picturePath: mxf.path, title: "EN-FR")
        let other = composition(picturePath: mxf.path, title: "EN-XX")
        let id = UUID()
        let url = try SubtitleHandoff.write(track: track(id), sourceID: id,
                                            compositions: [wanted, other])
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }

        let metadata = try XCTUnwrap(try ProjectArchive.read(from: url).document.featureMetadata)
        let single = try JSONDecoder().decode(
            DCPComposition.self, from: try XCTUnwrap(metadata[DCPComposition.featureMetadataKey]))
        XCTAssertEqual(single.uuid, wanted.uuid)
    }

    /// Essence that has moved must NOT be handed over: AlphaSUB would take its
    /// DCP-resume branch and then fail to build a frame source, which presents
    /// as a project that opens with no picture and no explanation.
    func testAMovedPackageIsNotHandedOver() throws {
        let id = UUID()
        let url = try SubtitleHandoff.write(
            track: track(id), sourceID: id,
            compositions: [composition(picturePath: "/gone/picture.mxf")])
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }

        let document = try ProjectArchive.read(from: url).document
        XCTAssertNil(document.featureMetadata?[DCPComposition.featureMetadataKey])
    }

    func testACompositionWithNoPictureIsNotHandedOver() throws {
        let id = UUID()
        let url = try SubtitleHandoff.write(track: track(id), sourceID: id,
                                            compositions: [composition(picturePath: nil)])
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }

        XCTAssertNil(try ProjectArchive.read(from: url).document
                        .featureMetadata?[DCPComposition.featureMetadataKey])
    }

    /// With no package, an ordinary movie still goes over as the reference —
    /// but never both, because AlphaSUB's DCP branch returns before it ever
    /// looks at `mediaReference`.
    func testAPlainReferenceMovieIsUsedWhenThereIsNoPackage() throws {
        let id = UUID()
        let movie = URL(fileURLWithPath: "/tmp/proxy.mov")
        let url = try SubtitleHandoff.write(track: track(id), sourceID: id,
                                            referenceMedia: movie)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }

        let document = try ProjectArchive.read(from: url).document
        XCTAssertEqual(document.mediaReference?.url, movie)
        XCTAssertNil(document.featureMetadata?[DCPComposition.featureMetadataKey])
    }

    func testThePackageWinsOverAReferenceMovie() throws {
        let mxf = try stagedEssence()
        let id = UUID()
        let url = try SubtitleHandoff.write(
            track: track(id), sourceID: id,
            compositions: [composition(picturePath: mxf.path)],
            referenceMedia: URL(fileURLWithPath: "/tmp/proxy.mov"))
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }

        let document = try ProjectArchive.read(from: url).document
        XCTAssertNotNil(document.featureMetadata?[DCPComposition.featureMetadataKey])
        XCTAssertNil(document.mediaReference,
                     "AlphaSUB's DCP branch returns before it reads mediaReference; "
                       + "setting both would only mislead a reader of the file")
    }

    // MARK: The reel binding crosses with the track

    // AlphaSUB has no `DCPSubtitleSource`: only the track crosses. It therefore
    // had to INFER a reel-local binding from the handed-over composition's
    // subtitle slots, and a project whose subtitles were imported as files and
    // dragged onto reels handed over nothing at all — so reel 2's cues were
    // drawn one reel-1 duration early. Stamping the binding is what removes the
    // guess, and it only became safe once both exports stopped reading the
    // stamp (`DCPExportPlanner.subtitleTiming`).

    func testAReelLocalBindingIsStampedOntoTheOutgoingTrack() throws {
        let id = UUID()
        let cpl = UUID()
        let url = try SubtitleHandoff.write(
            track: track(id), sourceID: id,
            bindings: [id: .reelLocal(compositionID: cpl, reelIndex: 2)])
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }

        let back = try XCTUnwrap(SubtitleHandoff.readBack(from: url, sourceID: id))
        XCTAssertEqual(back.metadata[DCPPackageReader.reelLocalMetadataKey], "1")
        XCTAssertEqual(back.metadata[DCPPackageReader.reelIndexMetadataKey], "2")
        XCTAssertEqual(back.metadata[DCPPackageReader.reelCompositionMetadataKey],
                       cpl.uuidString,
                       "the CPL id, or AlphaSUB resolves the reel against the wrong composition")
    }

    /// The stamp is a projection of the binding, not an accumulation. A source
    /// rebound to composition time whose track still carried the reader's old
    /// stamp would tell AlphaSUB to shift cues that are already absolute.
    func testACompositionTimeBindingClearsAStaleStamp() throws {
        let id = UUID()
        var t = track(id)
        t.metadata[DCPPackageReader.reelLocalMetadataKey] = "1"
        t.metadata[DCPPackageReader.reelIndexMetadataKey] = "3"
        t.metadata[DCPPackageReader.reelCompositionMetadataKey] = UUID().uuidString

        let url = try SubtitleHandoff.write(track: t, sourceID: id,
                                            bindings: [id: .compositionTime])
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }

        let back = try XCTUnwrap(SubtitleHandoff.readBack(from: url, sourceID: id))
        XCTAssertNil(back.metadata[DCPPackageReader.reelLocalMetadataKey])
        XCTAssertNil(back.metadata[DCPPackageReader.reelIndexMetadataKey])
        XCTAssertNil(back.metadata[DCPPackageReader.reelCompositionMetadataKey])
    }

    /// No binding given is "no opinion", not "composition time": a track
    /// imported from a multi-reel package already carries the reader's stamp,
    /// and dropping it would put its cues a reel early in AlphaSUB.
    func testNoBindingLeavesTheTracksOwnStampAlone() throws {
        let id = UUID()
        var t = track(id)
        t.metadata[DCPPackageReader.reelLocalMetadataKey] = "1"
        t.metadata[DCPPackageReader.reelIndexMetadataKey] = "1"

        let url = try SubtitleHandoff.write(track: t, sourceID: id)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }

        let back = try XCTUnwrap(SubtitleHandoff.readBack(from: url, sourceID: id))
        XCTAssertEqual(back.metadata[DCPPackageReader.reelLocalMetadataKey], "1")
        XCTAssertEqual(back.metadata[DCPPackageReader.reelIndexMetadataKey], "1")
    }

    /// Each reel of a whole-package handoff carries its OWN reel index. One
    /// wrong index here is a reel of subtitles drawn against another reel's
    /// picture, which is exactly the bug this feature is meant to catch.
    func testEachTrackOfAPackageHandoffIsStampedWithItsOwnReel() throws {
        let first = UUID(), second = UUID()
        let cpl = UUID()
        let url = SubtitleHandoff.directory
            .appendingPathComponent("bindings-\(UUID().uuidString.prefix(8)).alphasub")
        try SubtitleHandoff.write(
            tracks: [(track(first), first), (track(second), second)], to: url,
            bindings: [first: .reelLocal(compositionID: cpl, reelIndex: 0),
                       second: .reelLocal(compositionID: cpl, reelIndex: 1)])
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }

        XCTAssertEqual(try SubtitleHandoff.readBack(from: url, sourceID: first)?
                        .metadata[DCPPackageReader.reelIndexMetadataKey], "0")
        XCTAssertEqual(try SubtitleHandoff.readBack(from: url, sourceID: second)?
                        .metadata[DCPPackageReader.reelIndexMetadataKey], "1")
    }

    /// Composition time has to be said out loud, not merely left unsaid.
    /// AlphaSUB reads a naming reel slot on an unstamped track as a foreign
    /// reel-local binding and shifts the cues; the reel INDEX without the flag
    /// is the spelling that means "composition time, and this is the reel it
    /// feeds" — the mirror rule `ReelTimebase` is built on.
    func testACompositionTimeSourceNamedByAReelIsStampedWithoutTheFlag() throws {
        let mxf = try stagedEssence()
        let id = UUID()
        var comp = composition(picturePath: mxf.path)
        comp.reels[0].subtitle = .projectSubtitle(trackID: id, editRateNum: 24, duration: 240)

        let url = try SubtitleHandoff.write(track: track(id), sourceID: id,
                                            compositions: [comp],
                                            bindings: [id: .compositionTime])
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }

        let back = try XCTUnwrap(SubtitleHandoff.readBack(from: url, sourceID: id))
        XCTAssertNil(back.metadata[DCPPackageReader.reelLocalMetadataKey],
                     "the flag is what would shift the cues")
        XCTAssertEqual(back.metadata[DCPPackageReader.reelIndexMetadataKey], "0")
        XCTAssertEqual(back.metadata[DCPPackageReader.reelCompositionMetadataKey],
                       comp.uuid.uuidString)
    }

    /// The cues still come home from a package-carrying archive.
    func testTheRoundTripStillWorksWithAPackageAttached() throws {
        let mxf = try stagedEssence()
        let id = UUID()
        let url = try SubtitleHandoff.write(track: track(id), sourceID: id,
                                            compositions: [composition(picturePath: mxf.path)])
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }

        let back = try XCTUnwrap(SubtitleHandoff.readBack(from: url, sourceID: id))
        XCTAssertEqual(back.id, id)
        XCTAssertEqual(back.subtitles.count, 2)
    }
}
