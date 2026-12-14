import XCTest
import AlphaSubCore
import AlphaSubDCPNaming
import AlphaSubDCPRead
import AlphaSubDCPWrite
@testable import AlphaDCPKit

/// What the Reformat tab is pointed at, and whether it may act on it.
///
/// A reformat rewrites a track's cues; whether the package then changes is
/// decided by the reel slot carrying the subtitle. A slot that still holds the
/// imported FILE ships that file, so a reformat of its parsed track would be
/// announced and never leave the project. These pin which subtitle a selection
/// means, how it is carried, and every case in which taking a file slot over
/// would lose or move something.
final class SubtitleReformatTargetTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("reformat-target-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: Fixtures

    /// A cue in 24 fps frames. One second long, one second in, unless said.
    private func cue(_ text: String = "Bonjour", from: Int64 = 24, to: Int64 = 48) -> Subtitle {
        Subtitle(startTime: Timecode(totalFrames: from, frameRate: .fps24),
                 endTime: Timecode(totalFrames: to, frameRate: .fps24),
                 textBlocks: [TextBlock(plainText: text)], isAI: false)
    }

    /// Reels of the given lengths at 24 fps, each with a picture and no
    /// subtitle slot. 240 frames is ten seconds.
    private func composition(_ title: String = "CPL",
                             reels durations: [Int] = [240],
                             standard: DCPStandard = .smpte) -> DCPComposition {
        var composition = DCPComposition(uuid: UUID(), standard: standard, title: title)
        composition.editRateNum = 24
        composition.editRateDen = 1
        composition.reels = durations.map { duration in
            DCPReel(picture: DCPAssetRef(kind: .picture, editRateNum: 24,
                                         intrinsicDuration: duration, duration: duration))
        }
        return composition
    }

    /// The slot an imported package leaves on a reel: the file, no source.
    private func fileSlot(_ path: String, duration: Int = 240, entryPoint: Int = 0) -> DCPAssetRef {
        DCPAssetRef(kind: .subtitle, editRateNum: 24,
                    intrinsicDuration: duration + entryPoint, entryPoint: entryPoint,
                    duration: duration, filePath: path)
    }

    private func store(_ compositions: [DCPComposition] = [],
                       standard: DCPStandard = .smpte) -> DCPProjectStore {
        DCPProjectStore(project: DCPProject(title: "Film", standard: standard,
                                            compositions: compositions))
    }

    /// A parsed subtitle with its cues in memory. `cues: nil` leaves the track
    /// unloaded.
    @discardableResult
    private func addSource(to store: DCPProjectStore,
                           name: String = "FR",
                           language: String = "fr",
                           cues: [Subtitle]? = nil,
                           defaultCues: Bool = true,
                           binding: DCPSubtitleSource.Binding = .compositionTime,
                           compositionID: UUID? = nil,
                           readFrom path: String? = nil,
                           locked: Bool = false) -> UUID {
        let id = UUID()
        let content = cues ?? (defaultCues ? [cue()] : nil)
        var track = content.map {
            Track(id: id, name: name, language: LanguageCode(language), subtitles: $0)
        }
        if locked { track?.isLocked = true }
        store.addSource(DCPSubtitleSource(
            id: id, name: name, language: language,
            origin: .embedded(entry: DCPProjectArchive.embeddedEntry(for: id)),
            binding: binding,
            cachedCueCount: content?.count ?? 0,
            compositionID: compositionID,
            sourceAssetPath: path), track: track)
        return id
    }

    /// What a single-reel import makes: one reel holding the package's file,
    /// and the track parsed from it, composition time, tied to the CPL only
    /// for display.
    private func singleReelImport(path: String = "/pkg/sub.mxf",
                                  reelDuration: Int = 240,
                                  entryPoint: Int = 0,
                                  cues: [Subtitle]? = nil,
                                  standard: DCPStandard = .smpte)
        -> (store: DCPProjectStore, sourceID: UUID, compositionID: UUID) {
        var cpl = composition(reels: [reelDuration], standard: standard)
        cpl.reels[0].subtitle = fileSlot(path, duration: reelDuration, entryPoint: entryPoint)
        let store = store([cpl], standard: standard)
        let id = addSource(to: store, cues: cues, compositionID: cpl.uuid, readFrom: path)
        return (store, id, cpl.uuid)
    }

    /// What a multi-reel import makes: one reel-local track per reel, each
    /// reel re-pointed at its track by the reader.
    private func multiReelImport(reels count: Int = 3, language: String = "fr")
        -> (store: DCPProjectStore, sourceIDs: [UUID], compositionID: UUID) {
        let cpl = composition(reels: Array(repeating: 240, count: count))
        let store = store([cpl])
        let ids = (0..<count).map { index -> UUID in
            let id = addSource(to: store, name: "R\(index + 1)", language: language,
                               compositionID: cpl.uuid, readFrom: "/pkg/sub_r\(index + 1).mxf")
            store.assign(sourceID: id, toReel: index, of: cpl.uuid)
            return id
        }
        return (store, ids, cpl.uuid)
    }

    private func target(_ id: UUID, _ store: DCPProjectStore,
                        file: StaticString = #filePath, line: UInt = #line) throws -> SubtitleReformatTarget {
        try XCTUnwrap(SubtitleReformatTarget.target(for: id, store: store), file: file, line: line)
    }

    // MARK: Which subtitle a selection means

    /// The Bin row of a subtitle source carries the source's own id.
    func testASubtitleSourceIDIsThatSource() throws {
        let (store, ids, _) = multiReelImport()
        guard case .target(let target) = SubtitleReformatTarget.resolution(selectedID: ids[1], store: store) else {
            return XCTFail("a subtitle source is a target")
        }
        XCTAssertEqual(target.sourceID, ids[1])
        XCTAssertEqual(target, try self.target(ids[1], store))
    }

    /// The outline's Subtitle row of a single-reel import carries the pool
    /// asset's id — the slot names a file and no source. The operator clicked
    /// "the subtitle"; the cues read from that file are what is meant.
    func testASubtitleFileOnAReelIsTheTrackParsedFromIt() throws {
        let (store, sourceID, compositionID) = singleReelImport(path: "/pkg/sub.mxf")
        let assetID = store.addPoolAsset(DCPPoolAsset(name: "sub.mxf", kind: .subtitle,
                                                      path: "/pkg/sub.mxf"))
        guard case .target(let target) = SubtitleReformatTarget.resolution(selectedID: assetID, store: store) else {
            return XCTFail("the file's parsed track is the target")
        }
        XCTAssertEqual(target.sourceID, sourceID)
        XCTAssertEqual(target.carriage, .packageFile([
            .init(compositionID: compositionID, reelIndex: 0, path: "/pkg/sub.mxf")]))
    }

    /// The selection holds five kinds of id and goes stale: it is not cleared
    /// when another project opens. None of these is a subtitle.
    func testAnythingThatIsNotASubtitleIsNothing() {
        let (store, _, _) = singleReelImport()
        let picture = store.addPoolAsset(DCPPoolAsset(name: "j2c.mxf", kind: .picture,
                                                      path: "/pkg/j2c.mxf"))
        XCTAssertEqual(SubtitleReformatTarget.resolution(selectedID: nil, store: store), .none)
        XCTAssertEqual(SubtitleReformatTarget.resolution(selectedID: UUID(), store: store), .none)
        XCTAssertEqual(SubtitleReformatTarget.resolution(selectedID: picture, store: store), .none)
        XCTAssertNil(SubtitleReformatTarget.target(for: UUID(), store: store))
        XCTAssertNil(SubtitleReformatTarget.target(for: picture, store: store))
    }

    /// An encrypted subtitle MXF with no key lands in the Assets with no track
    /// beside it. It ships as it is; there is nothing to reformat, and the tab
    /// says which file by the name the operator gave it.
    func testASubtitleFileNothingWasParsedFromIsOpaque() {
        var cpl = composition()
        cpl.reels[0].subtitle = fileSlot("/pkg/encrypted.mxf")
        let store = store([cpl])
        let assetID = store.addPoolAsset(DCPPoolAsset(name: "encrypted.mxf", kind: .subtitle,
                                                      path: "/pkg/encrypted.mxf"))
        XCTAssertEqual(SubtitleReformatTarget.resolution(selectedID: assetID, store: store),
                       .opaque(name: "encrypted.mxf"))

        store.renamePoolAsset(assetID, to: "French subtitles")
        XCTAssertEqual(SubtitleReformatTarget.resolution(selectedID: assetID, store: store),
                       .opaque(name: "French subtitles"))
    }

    /// Importing a subtitle MXF makes it a file in the Assets AND a track.
    /// Selecting the file before it is on any reel must not claim AlphaDCP
    /// holds no cues for it: the track is right beside it.
    func testASubtitleFileOnNoReelStillFindsItsTrack() throws {
        let store = store([composition()])
        let assetID = store.addPoolAsset(DCPPoolAsset(name: "sub.mxf", kind: .subtitle,
                                                      path: "/bin/sub.mxf"))
        let sourceID = addSource(to: store, readFrom: "/bin/../bin/sub.mxf")
        guard case .target(let target) = SubtitleReformatTarget.resolution(selectedID: assetID, store: store) else {
            return XCTFail("the track read from the file is the target")
        }
        XCTAssertEqual(target.sourceID, sourceID)
        XCTAssertEqual(target.carriage, .unplaced)
        XCTAssertNil(target.blocker)
    }

    /// After a reformat took the reel over, the selection is still the pool
    /// asset's id. Resolving it through file slots alone would find none and
    /// call the subtitle opaque the moment after reformatting it.
    func testAFileWhoseReelWasTakenOverStillFindsItsTrack() throws {
        let (store, sourceID, compositionID) = singleReelImport(path: "/pkg/sub.mxf")
        let assetID = store.addPoolAsset(DCPPoolAsset(name: "sub.mxf", kind: .subtitle,
                                                      path: "/pkg/sub.mxf"))
        store.assign(sourceID: sourceID, toReel: 0, of: compositionID)

        guard case .target(let target) = SubtitleReformatTarget.resolution(selectedID: assetID, store: store) else {
            return XCTFail("the taken-over track is still the target")
        }
        XCTAssertEqual(target.sourceID, sourceID)
        XCTAssertEqual(target.carriage, .authored)
        XCTAssertNil(target.slotToTakeOver)
    }

    /// Two CPLs of one package can name the same subtitle asset. The reader
    /// parses it once per CPL and both tracks record the same path. Each reel
    /// belongs to its own CPL's track, so neither is "feeding two reels" —
    /// and that is the carriage's answer too: the reel a reformat does not
    /// take over is exported from its own track, not from the reformatted one.
    func testTwoCPLsSharingOneFileEachCarryTheirOwnTrack() throws {
        var first = composition("OV")
        var second = composition("VF")
        first.reels[0].subtitle = fileSlot("/pkg/sub.mxf")
        second.reels[0].subtitle = fileSlot("/pkg/sub.mxf")
        let store = store([first, second])
        let a = addSource(to: store, name: "OV", compositionID: first.uuid, readFrom: "/pkg/sub.mxf")
        let b = addSource(to: store, name: "VF", compositionID: second.uuid, readFrom: "/pkg/sub.mxf")

        XCTAssertEqual(try target(a, store).carriage,
                       .packageFile([.init(compositionID: first.uuid, reelIndex: 0, path: "/pkg/sub.mxf")]))
        XCTAssertEqual(try target(b, store).carriage,
                       .packageFile([.init(compositionID: second.uuid, reelIndex: 0, path: "/pkg/sub.mxf")]))
        XCTAssertNil(try target(a, store).blocker)
        XCTAssertNil(try target(b, store).blocker)

        // The file then stands for two tracks. The CPL on screen decides;
        // with nothing said, the first in reel order.
        let assetID = store.addPoolAsset(DCPPoolAsset(name: "sub.mxf", kind: .subtitle,
                                                      path: "/pkg/sub.mxf"))
        func resolved(preferring id: UUID?) -> UUID? {
            guard case .target(let target) = SubtitleReformatTarget.resolution(
                selectedID: assetID, store: store, preferredCompositionID: id) else { return nil }
            return target.sourceID
        }
        XCTAssertEqual(resolved(preferring: nil), a)
        XCTAssertEqual(resolved(preferring: first.uuid), a)
        XCTAssertEqual(resolved(preferring: second.uuid), b)

        // Reformatting the first takes over its reel alone. The tab goes on
        // calling the second reel the second track's, and an export that has
        // to write that reel from cues (the MXF into InterOp) uses them.
        let slot = try XCTUnwrap(try target(a, store).slotToTakeOver)
        store.assign(sourceID: a, toReel: slot.reelIndex, of: slot.compositionID)
        XCTAssertEqual(try target(a, store).carriage, .authored)
        XCTAssertEqual(try target(b, store).carriage,
                       .packageFile([.init(compositionID: second.uuid, reelIndex: 0, path: "/pkg/sub.mxf")]))
        XCTAssertNil(try target(b, store).blocker)
        let vf = try XCTUnwrap(store.project.composition(second.uuid))
        XCTAssertEqual(DCPReelSubtitleCarriage.decide(reel: vf.reels[0], of: vf, in: store.project,
                                                      standard: .interop,
                                                      loadedTrackIDs: Set(store.allTracks().keys)),
                       .importedTrack(b, assetPath: "/pkg/sub.mxf", converted: true))
    }

    /// The tab and the export ask one function which track a file slot stands
    /// for. Checked slot by slot over the shapes a project takes — two CPLs on
    /// one asset, a duplicate with no track of its own, a project from before
    /// the path was recorded — so a second rule cannot grow back on either
    /// side without this noticing.
    func testTheTabAndTheExportNameTheSameTrackForEveryFileSlot() throws {
        var ov = composition("OV"), vf = composition("VF"), copy = composition("VF copy")
        var old = composition("Older project")
        ov.reels[0].subtitle = fileSlot("/pkg/sub.xml")
        vf.reels[0].subtitle = fileSlot("/pkg/sub.xml")
        copy.reels[0].subtitle = fileSlot("/pkg/sub.xml")
        old.reels[0].subtitle = fileSlot("/pkg/other.xml")
        let store = store([ov, vf, copy, old])
        let a = addSource(to: store, name: "OV", compositionID: ov.uuid, readFrom: "/pkg/sub.xml")
        let b = addSource(to: store, name: "VF", compositionID: vf.uuid, readFrom: "/pkg/sub.xml")
        let c = addSource(to: store, name: "Old", compositionID: old.uuid, readFrom: nil)
        let loaded = Set(store.allTracks().keys)

        var seen: [UUID: [SubtitleReformatTarget.Slot]] = [:]
        for composition in store.project.compositions {
            guard case .importedTrack(let id, let path, _) = DCPReelSubtitleCarriage.decide(
                reel: composition.reels[0], of: composition, in: store.project,
                standard: .interop, loadedTrackIDs: loaded) else {
                return XCTFail("“\(composition.title)” has a parsed track to write")
            }
            seen[id, default: []].append(.init(compositionID: composition.uuid, reelIndex: 0, path: path))
        }
        XCTAssertEqual(Set(seen.keys), [a, b, c])
        for (id, slots) in seen {
            XCTAssertEqual(try target(id, store).carriage, .packageFile(slots))
        }
        // The duplicate has no track of its own and falls to the first one
        // read from the file, which is then on two reels and left alone.
        XCTAssertEqual(try target(a, store).blocker, .feedsSeveralReels(2))
        XCTAssertNil(try target(b, store).blocker)
    }

    // MARK: How it is carried

    /// The flagship case, and the one the first draft had wrong: a five-reel
    /// DCP is NOT five files waiting to be taken over. The reader already
    /// re-pointed every reel at its parsed track, so a reformat simply shows
    /// in the next package and nothing needs consenting to.
    func testAMultiReelImportIsAlreadyWrittenFromItsCues() throws {
        let (store, ids, _) = multiReelImport(reels: 3)
        for id in ids {
            let target = try target(id, store)
            XCTAssertEqual(target.carriage, .authored)
            XCTAssertNil(target.blocker)
            XCTAssertNil(target.slotToTakeOver)
        }
        // "All 3 tracks of this CPL": the other reels, in reel order.
        XCTAssertEqual(try target(ids[1], store).siblingIDs, [ids[0], ids[2]])
        XCTAssertEqual(try target(ids[2], store).siblingIDs, [ids[0], ids[1]])
    }

    /// A single-reel import leaves the package's file on the reel. That one
    /// slot is what a reformat has to take over, and it may.
    func testASingleReelImportShipsThePackageFile() throws {
        let (store, sourceID, compositionID) = singleReelImport(path: "/pkg/sub.xml")
        let target = try target(sourceID, store)
        let slot = SubtitleReformatTarget.Slot(compositionID: compositionID, reelIndex: 0,
                                               path: "/pkg/sub.xml")
        XCTAssertEqual(target.carriage, .packageFile([slot]))
        XCTAssertNil(target.blocker)
        XCTAssertEqual(target.slotToTakeOver, slot)
        XCTAssertEqual(target.siblingIDs, [], "a single-reel composition has one subtitle")
    }

    /// A project saved before the import recorded which file a track was read
    /// from: the carriage still knows the one composition-time track of a
    /// single-reel CPL, and so does this.
    func testAnOlderProjectWithoutTheRecordedPathIsStillAPackageFile() throws {
        var cpl = composition()
        cpl.reels[0].subtitle = fileSlot("/pkg/sub.mxf")
        let store = store([cpl])
        let id = addSource(to: store, compositionID: cpl.uuid, readFrom: nil)
        XCTAssertEqual(try target(id, store).carriage,
                       .packageFile([.init(compositionID: cpl.uuid, reelIndex: 0, path: "/pkg/sub.mxf")]))
    }

    /// An SRT brought into the Assets and not placed yet: its cues change, no
    /// package does.
    func testASourceOnNoReelIsUnplaced() throws {
        let store = store([composition()])
        let id = addSource(to: store, readFrom: "/files/film.srt")
        let target = try target(id, store)
        XCTAssertEqual(target.carriage, .unplaced)
        XCTAssertNil(target.blocker)
        XCTAssertEqual(target.siblingIDs, [], "it belongs to no composition")
    }

    /// The standard is chosen later, in the Export window. The same MXF slot
    /// is a passthrough for SMPTE and written from the cues for InterOp; a
    /// carriage that followed today's standard would let a reformat through
    /// that a SMPTE export then drops. The slot's shape is the only input.
    func testTheCarriageDoesNotDependOnTheStandard() throws {
        for path in ["/pkg/sub.mxf", "/pkg/sub.xml"] {
            let smpte = singleReelImport(path: path, standard: .smpte)
            let interop = singleReelImport(path: path, standard: .interop)
            guard case .packageFile(let a) = try target(smpte.sourceID, smpte.store).carriage,
                  case .packageFile(let b) = try target(interop.sourceID, interop.store).carriage else {
                return XCTFail("\(path) is a package file under either standard")
            }
            XCTAssertEqual(a.map(\.path), [path])
            XCTAssertEqual(b.map(\.path), [path])
        }
    }

    /// What the take-over does, seen from here: `store.assign` keeps the file
    /// reference on the slot and adds the source, and the source outranks the
    /// file. The subtitle is then an ordinary authored one.
    func testAfterTheTakeOverTheSourceIsAuthored() throws {
        let (store, sourceID, compositionID) = singleReelImport()
        let slot = try XCTUnwrap(try target(sourceID, store).slotToTakeOver)
        store.assign(sourceID: sourceID, toReel: slot.reelIndex, of: slot.compositionID)

        let after = try target(sourceID, store)
        XCTAssertEqual(after.carriage, .authored)
        XCTAssertNil(after.blocker)
        XCTAssertEqual(store.project.subtitleSource(sourceID)?.binding,
                       .reelLocal(compositionID: compositionID, reelIndex: 0))
    }

    // MARK: A file that feeds more than one reel

    /// Cut Reel gives both halves the same subtitle file. `assign` binds one
    /// slot only, so the other half would go on shipping the file as it was:
    /// half a film reformatted, with nothing said.
    func testAFileFeedingBothHalvesOfACutReelIsRefused() throws {
        let (store, sourceID, compositionID) = singleReelImport(reelDuration: 240)
        XCTAssertNil(store.cutReel(0, atLocalOffset: 120, of: compositionID))

        let target = try target(sourceID, store)
        guard case .packageFile(let slots) = target.carriage else {
            return XCTFail("still the package's file")
        }
        XCTAssertEqual(slots.map(\.reelIndex), [0, 1])
        XCTAssertEqual(target.blocker, .feedsSeveralReels(2))
        XCTAssertNil(target.slotToTakeOver)
    }

    /// Duplicate CPL — the multi-version workflow — copies the reels with
    /// their subtitle references, so two compositions name the one file.
    func testAFileNamedByADuplicatedCPLIsRefused() throws {
        let (store, sourceID, compositionID) = singleReelImport()
        var copy = try XCTUnwrap(store.project.composition(compositionID))
        copy.uuid = UUID()
        copy.title = "CPL copy"
        store.addComposition(copy)

        let target = try target(sourceID, store)
        XCTAssertEqual(target.carriage, .packageFile([
            .init(compositionID: compositionID, reelIndex: 0, path: "/pkg/sub.mxf"),
            .init(compositionID: copy.uuid, reelIndex: 0, path: "/pkg/sub.mxf")]))
        XCTAssertEqual(target.blocker, .feedsSeveralReels(2))
    }

    /// A subtitle MXF from the Assets, its track dragged onto reel 1 and the
    /// file itself placed on reel 2. One file slot — but taking it over would
    /// make `assign` vacate reel 1, which would then export with no subtitle.
    /// Every reel the source is on counts, not only the ones shipping the file.
    func testAFileOnOneReelWhoseTrackIsOnAnotherIsRefused() throws {
        let cpl = composition(reels: [240, 240])
        let store = store([cpl])
        let assetID = store.addPoolAsset(DCPPoolAsset(name: "sub.mxf", kind: .subtitle,
                                                      path: "/bin/sub.mxf"))
        let sourceID = addSource(to: store, readFrom: "/bin/sub.mxf")
        store.assign(sourceID: sourceID, toReel: 0, of: cpl.uuid)
        XCTAssertTrue(store.placePoolAsset(assetID, onReel: 1, of: cpl.uuid))

        let target = try target(sourceID, store)
        XCTAssertEqual(target.carriage, .packageFile([
            .init(compositionID: cpl.uuid, reelIndex: 1, path: "/bin/sub.mxf")]))
        XCTAssertEqual(target.blocker, .feedsSeveralReels(2))
        XCTAssertNil(target.slotToTakeOver, "one file slot, and still not one to take")
    }

    /// The same source named by two reels (a duplicated CPL of a multi-reel
    /// import) needs no take-over: both reels are written from the cues, and
    /// both follow.
    func testASourceNamedByTwoReelsIsNotRefused() throws {
        let (store, ids, compositionID) = multiReelImport(reels: 2)
        var copy = try XCTUnwrap(store.project.composition(compositionID))
        copy.uuid = UUID()
        store.addComposition(copy)

        let target = try target(ids[0], store)
        XCTAssertEqual(target.carriage, .authored)
        XCTAssertNil(target.blocker)
    }

    // MARK: Take-overs that would change the timing

    /// A slot that starts into the file. The package played it from its
    /// EntryPoint; written from the cues, the ones before it are no longer
    /// skipped.
    func testASlotThatStartsIntoTheFileNeedsTrimming() throws {
        let (store, sourceID, _) = singleReelImport(entryPoint: 48)
        XCTAssertEqual(try target(sourceID, store).blocker, .needsTrimming)
    }

    /// The file's tail past the end of the reel was simply not played. Written
    /// from the cues it is a subtitle overrun — an export blocker and a QC
    /// error — so the reformat would have broken a package that was fine.
    func testACuePastTheEndOfTheReelNeedsTrimming() throws {
        // Ends at frame 241 of a 240-frame reel.
        let over = singleReelImport(cues: [cue(), cue(from: 200, to: 241)])
        XCTAssertEqual(try target(over.sourceID, over.store).blocker, .needsTrimming)

        // Ending ON the last frame is inside: the same rule `SubtitleReelFit`
        // applies, so the tab and the export agree on the same cue.
        let exact = singleReelImport(cues: [cue(), cue(from: 200, to: 240)])
        XCTAssertNil(try target(exact.sourceID, exact.store).blocker)

        // Before the reel starts: what a rebased EntryPoint leaves behind.
        let early = singleReelImport(cues: [cue(from: -24, to: 12), cue()])
        XCTAssertEqual(try target(early.sourceID, early.store).blocker, .needsTrimming)
    }

    /// A 428-7 document may declare its own `StartTime` — 01:00:00:00 as a
    /// rule — and the importer keeps its cues on that base. The writer takes
    /// them back to zero, so what would ship is ten seconds in, inside the
    /// reel. Measured on the raw times every such import was an hour "past the
    /// end of the reel", and the tab refused it with a reason that was untrue.
    func testASubtitleThatDeclaresItsOwnStartTimeIsMeasuredAsItWillBeWritten() throws {
        let hour: Int64 = 3600 * 24
        func smpteImport(cues: [Subtitle], origin: String? = "dcp_smpte")
            -> (store: DCPProjectStore, sourceID: UUID) {
            let made = singleReelImport(reelDuration: 240, cues: cues)
            var track = made.store.track(for: made.sourceID)!
            track.formatOrigin = origin
            track.timecodeOffset = Timecode(totalFrames: hour, frameRate: .fps24)
            made.store.setTrack(track, for: made.sourceID)
            return (made.store, made.sourceID)
        }

        let inside = smpteImport(cues: [cue(from: hour + 24, to: hour + 48),
                                        cue(from: hour + 200, to: hour + 240)])
        XCTAssertNil(try target(inside.sourceID, inside.store).blocker)
        XCTAssertNotNil(try target(inside.sourceID, inside.store).slotToTakeOver)

        // Rebased, this one still ends a frame past the reel.
        let over = smpteImport(cues: [cue(from: hour + 200, to: hour + 241)])
        XCTAssertEqual(try target(over.sourceID, over.store).blocker, .needsTrimming)

        // A cue from before the declared start would be written at a negative
        // time.
        let early = smpteImport(cues: [cue(from: hour - 24, to: hour + 12)])
        XCTAssertEqual(try target(early.sourceID, early.store).blocker, .needsTrimming)

        // On any other track the offset is a resync artifact: the writer
        // ships the times as they are, an hour past this reel.
        let resynced = smpteImport(cues: [cue(from: hour + 24, to: hour + 48)], origin: "srt")
        XCTAssertEqual(try target(resynced.sourceID, resynced.store).blocker, .needsTrimming)
    }

    /// A single-reel import's cues count from the composition's start and are
    /// drawn there. Once a reel has been put in front, taking the slot over
    /// would make them reel-local and move every cue on the viewer by the
    /// length of that reel — "timing is not touched" would be false.
    func testCompositionTimeCuesOnALaterReelNeedTrimming() throws {
        var cpl = composition(reels: [240, 240])
        cpl.reels[1].subtitle = fileSlot("/pkg/sub.mxf")
        let store = store([cpl])
        let id = addSource(to: store, compositionID: cpl.uuid, readFrom: "/pkg/sub.mxf")
        XCTAssertEqual(try target(id, store).blocker, .needsTrimming)
    }

    /// A file placed on reel 2 from the Assets holds its own reel-local times
    /// and was never drawn at composition time: reel-local is exactly right.
    func testAFilePlacedOnALaterReelFromTheAssetsIsFine() throws {
        let cpl = composition(reels: [240, 240])
        let store = store([cpl])
        let assetID = store.addPoolAsset(DCPPoolAsset(name: "sub.mxf", kind: .subtitle,
                                                      path: "/bin/sub.mxf"))
        let id = addSource(to: store, readFrom: "/bin/sub.mxf")
        XCTAssertTrue(store.placePoolAsset(assetID, onReel: 1, of: cpl.uuid))

        let target = try target(id, store)
        XCTAssertEqual(target.slotToTakeOver,
                       .init(compositionID: cpl.uuid, reelIndex: 1, path: "/bin/sub.mxf"))
        XCTAssertNil(target.blocker)
    }

    /// None of this concerns a subtitle a reel already names: its cues are
    /// what ships today, overrun or not, and reformatting changes no timing.
    func testAnAuthoredSubtitleIsNeverAskedToBeTrimmed() throws {
        let cpl = composition(reels: [240])
        let store = store([cpl])
        let id = addSource(to: store, cues: [cue(from: 200, to: 400)])
        store.assign(sourceID: id, toReel: 0, of: cpl.uuid)
        XCTAssertNil(try target(id, store).blocker)
    }

    // MARK: The CPLs that carry it

    /// Duplicate CPL — the multi-version workflow — copies the reels with
    /// their subtitle references, so the variant and the original carry the
    /// same subtitles and a reformat of one is a reformat of both. It is not
    /// refused; the target says which CPLs, so the tab can name the other
    /// before anything is agreed to.
    func testASubtitleKnowsEveryCPLThatCarriesIt() throws {
        let (store, ids, compositionID) = multiReelImport(reels: 2)
        for id in ids {
            XCTAssertEqual(try target(id, store).carriedByCompositionIDs, [compositionID])
        }

        var copy = try XCTUnwrap(store.project.composition(compositionID))
        copy.uuid = UUID()
        copy.title = "CPL copy"
        store.addComposition(copy)
        // In the project's CPL order, once each.
        for id in ids {
            XCTAssertEqual(try target(id, store).carriedByCompositionIDs, [compositionID, copy.uuid])
        }

        // Carried as a file counts the same: it is the reel that says so.
        let single = singleReelImport()
        XCTAssertEqual(try target(single.sourceID, single.store).carriedByCompositionIDs,
                       [single.compositionID])
        var twin = try XCTUnwrap(single.store.project.composition(single.compositionID))
        twin.uuid = UUID()
        single.store.addComposition(twin)
        XCTAssertEqual(try target(single.sourceID, single.store).carriedByCompositionIDs,
                       [single.compositionID, twin.uuid])

        // Belonging to a CPL without being on one of its reels is not being
        // carried by it: no package changes.
        let loose = self.store([composition()])
        let unplaced = addSource(to: loose, compositionID: loose.project.compositions[0].uuid)
        XCTAssertEqual(try target(unplaced, loose).carriedByCompositionIDs, [])
    }

    // MARK: Subtitles that are left alone

    /// The parser has no `<Image>` handling: a PNG subtitle arrives as cues
    /// with no text. Written again from them, the MXF would hold empty
    /// `<Subtitle>` elements and none of its pictures — total loss.
    func testAPackageFileMadeOfImagesIsRefused() throws {
        let image = Subtitle(startTime: Timecode(totalFrames: 24, frameRate: .fps24),
                             endTime: Timecode(totalFrames: 48, frameRate: .fps24),
                             textBlocks: [], isAI: false)
        let pictures = singleReelImport(cues: [cue(), image])
        XCTAssertEqual(try target(pictures.sourceID, pictures.store).blocker, .imageSubtitles)

        // A `<Text>` that is there and blank carries nothing either.
        let blank = singleReelImport(cues: [cue("  ")])
        XCTAssertEqual(try target(blank.sourceID, blank.store).blocker, .imageSubtitles)
    }

    /// The same empty cue on a subtitle a reel already names costs nothing:
    /// it is written from the cues today, with or without a reformat.
    func testAnEmptyCueOnAnAuthoredSubtitleIsNotRefused() throws {
        let cpl = composition()
        let store = store([cpl])
        let id = addSource(to: store, cues: [cue(), cue("")])
        store.assign(sourceID: id, toReel: 0, of: cpl.uuid)
        XCTAssertNil(try target(id, store).blocker)
    }

    /// AlphaSUB's next save replaces the whole track with the copy it was
    /// handed, so a reformat here would be undone later under "Updated from
    /// AlphaSUB". The project's own record decides — an archive that cannot be
    /// reached right now is still a document AlphaSUB may save into.
    func testASubtitleOpenInAlphaSubIsLeftAlone() throws {
        let (store, ids, _) = multiReelImport(reels: 2)
        store.setHandoffLink(sourceID: ids[0],
                             archive: URL(fileURLWithPath: "/Volumes/Gone/handoff.alphasub"))
        XCTAssertEqual(try target(ids[0], store).blocker, .linkedToAlphaSub)
        XCTAssertNil(try target(ids[1], store).blocker)
        // Still a sibling: the tab counts it, and says it was skipped.
        XCTAssertEqual(try target(ids[1], store).siblingIDs, [ids[0]])

        store.removeHandoffLink(sourceID: ids[0])
        XCTAssertNil(try target(ids[0], store).blocker)
    }

    /// `track_locked` is AlphaSUB's protection against exactly this — text,
    /// timing and positioning refused — and it comes back with any track
    /// AlphaSUB returns. AlphaDCP has no control to unlock one.
    func testALockedTrackIsLeftAlone() throws {
        let cpl = composition()
        let store = store([cpl])
        let id = addSource(to: store, locked: true)
        store.assign(sourceID: id, toReel: 0, of: cpl.uuid)
        XCTAssertEqual(try target(id, store).blocker, .locked)
    }

    /// A source whose cues are not in memory, or that has none, has nothing to
    /// reformat. It still answers, so the tab can say so.
    func testASubtitleWithoutCuesHasNothingToReformat() throws {
        let store = store([composition()])
        let unloaded = addSource(to: store, defaultCues: false)
        let empty = addSource(to: store, cues: [])
        XCTAssertEqual(try target(unloaded, store).blocker, .noCues)
        XCTAssertEqual(try target(empty, store).blocker, .noCues)
    }

    /// One reason at a time, in a fixed order: nothing to reformat, then the
    /// two "someone else owns this" reasons, then what a take-over would cost.
    func testTheFirstReasonInOrderIsTheOneGiven() throws {
        // Linked and locked: linked.
        let (store, sourceID, compositionID) = singleReelImport(
            entryPoint: 48, cues: [cue(""), cue(from: 200, to: 400)])
        var track = try XCTUnwrap(store.track(for: sourceID))
        track.isLocked = true
        store.setTrack(track, for: sourceID)
        store.setHandoffLink(sourceID: sourceID, archive: URL(fileURLWithPath: "/tmp/x.alphasub"))
        XCTAssertEqual(try target(sourceID, store).blocker, .linkedToAlphaSub)

        store.removeHandoffLink(sourceID: sourceID)
        XCTAssertEqual(try target(sourceID, store).blocker, .locked)

        track.isLocked = false
        store.setTrack(track, for: sourceID)
        XCTAssertEqual(try target(sourceID, store).blocker, .imageSubtitles)

        // Text everywhere, but on two reels and starting into the file.
        track.subtitles = [cue(), cue(from: 200, to: 400)]
        store.setTrack(track, for: sourceID)
        var copy = try XCTUnwrap(store.project.composition(compositionID))
        copy.uuid = UUID()
        let copyID = store.addComposition(copy)
        XCTAssertEqual(try target(sourceID, store).blocker, .feedsSeveralReels(2))

        store.removeComposition(copyID)
        XCTAssertEqual(try target(sourceID, store).blocker, .needsTrimming)
    }

    // MARK: Siblings

    /// "All N tracks of this CPL" means this language. A bilingual package has
    /// two tracks per reel, and a French look is not to be stamped on the
    /// English ones because they share a reel.
    func testSiblingsShareTheCompositionAndTheLanguage() throws {
        let cpl = composition(reels: [240, 240])
        let other = composition("Trailer")
        let store = store([cpl, other])
        func add(_ name: String, _ language: String, on compositionID: UUID?) -> UUID {
            addSource(to: store, name: name, language: language, compositionID: compositionID)
        }
        let fr1 = add("FR 1", "fr-FR", on: cpl.uuid)
        let fr2 = add("FR 2", "FR-fr", on: cpl.uuid)
        let en = add("EN", "en", on: cpl.uuid)
        let untagged = add("?", "", on: cpl.uuid)
        let untagged2 = add("??", " ", on: cpl.uuid)
        let elsewhere = add("FR trailer", "fr-FR", on: other.uuid)
        let nowhere = add("FR loose", "fr-FR", on: nil)
        let unloaded = addSource(to: store, name: "FR 3", language: "fr-FR",
                                 defaultCues: false, compositionID: cpl.uuid)

        // Case does not make two languages.
        XCTAssertEqual(try target(fr1, store).siblingIDs, [fr2])
        XCTAssertEqual(try target(fr2, store).siblingIDs, [fr1])
        XCTAssertEqual(try target(en, store).siblingIDs, [])
        // An empty tag is "not stated", not "any": it matches only another.
        XCTAssertEqual(try target(untagged, store).siblingIDs, [untagged2])
        XCTAssertEqual(try target(elsewhere, store).siblingIDs, [])
        XCTAssertEqual(try target(nowhere, store).siblingIDs, [])
        // Its cues are not in memory: there is nothing to reformat on it, but
        // it sees the tracks that are.
        XCTAssertEqual(try target(unloaded, store).siblingIDs, [fr1, fr2])
    }

    /// Reel order is the film's order, whatever order the sources were added
    /// in — it is the order the tab lists "Also changes: …" in. A subtitle a
    /// reel carries only as a file counts for its composition too.
    func testSiblingsComeInReelOrder() throws {
        var cpl = composition(reels: [240, 240, 240])
        cpl.reels[0].subtitle = fileSlot("/bin/r1.mxf")
        let store = store([cpl])
        // Added last reel first.
        let r3 = addSource(to: store, name: "R3")
        let r2 = addSource(to: store, name: "R2")
        // On reel 1 only as a file from the Assets: no binding, no CPL of its own.
        let r1 = addSource(to: store, name: "R1", readFrom: "/bin/r1.mxf")
        store.assign(sourceID: r3, toReel: 2, of: cpl.uuid)
        store.assign(sourceID: r2, toReel: 1, of: cpl.uuid)

        XCTAssertEqual(try target(r3, store).siblingIDs, [r1, r2])
        XCTAssertEqual(try target(r1, store).siblingIDs, [r2, r3])
    }

    /// A CPL that has been removed binds nothing together: two leftovers of it
    /// are loose assets, not each other's siblings.
    func testLeftoversOfARemovedCompositionAreNotSiblings() throws {
        let store = store([composition()])
        let gone = UUID()
        let a = addSource(to: store, compositionID: gone)
        _ = addSource(to: store, compositionID: gone)
        XCTAssertEqual(try target(a, store).siblingIDs, [])
    }

    // MARK: Against real imports

    private func cueTrack() -> Track {
        var track = Track(name: "FR", language: LanguageCode("fr"))
        track.frameRate = .fps24
        track.subtitles = [Subtitle(startTime: Timecode.fromSeconds(1, frameRate: .fps24),
                                    endTime: Timecode.fromSeconds(3, frameRate: .fps24),
                                    textBlocks: [TextBlock(plainText: "Bonjour")], isAI: false)]
        return track
    }

    /// A real subtitle-only package, written by the writer.
    private func writePackage(standard: DCPStandard, reels: Int) throws -> URL {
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
            request, into: root.appendingPathComponent("in-\(standard.rawValue)-\(reels)")).packageURL
    }

    /// The store an import of `packageURL` makes — what
    /// `AlphaDCPModel.applyImported` does with the reader's result: the
    /// binding from the reader's reel stamps, the CPL, the recorded file.
    private func importedStore(_ packageURL: URL) throws -> DCPProjectStore {
        let result = try DCPPackageReader.read(packageURL: packageURL)
        let compositions = result.compositions.isEmpty ? [result.composition] : result.compositions
        var tracks: [UUID: Track] = [:]
        let sources = result.tracks.map { track -> DCPSubtitleSource in
            tracks[track.id] = track
            var binding = DCPSubtitleSource.Binding.compositionTime
            if track.metadata[DCPPackageReader.reelLocalMetadataKey] == "1",
               let index = track.metadata[DCPPackageReader.reelIndexMetadataKey].flatMap(Int.init),
               let cpl = track.metadata[DCPPackageReader.reelCompositionMetadataKey].flatMap(UUID.init(uuidString:)) {
                binding = .reelLocal(compositionID: cpl, reelIndex: index)
            }
            return DCPSubtitleSource(
                id: track.id, name: track.name, language: track.language.rawValue,
                origin: .embedded(entry: DCPProjectArchive.embeddedEntry(for: track.id)),
                binding: binding,
                style: DCPSubtitleStyle.extract(from: track),
                cachedCueCount: track.subtitles.count,
                sourceFormat: track.formatOrigin,
                compositionID: compositions[0].uuid,
                sourceAssetPath: track.metadata[DCPPackageReader.sourceAssetMetadataKey])
        }
        let project = DCPProject(title: "Imported", standard: compositions[0].standard,
                                 compositions: compositions, subtitleSources: sources)
        return DCPProjectStore(project: project, tracks: tracks)
    }

    /// The whole path on a package the writer wrote and the reader read, in
    /// both standards: a single-reel import is a package file with one slot
    /// that may be taken over, and once `store.assign` has done it the reel is
    /// written from the cues whichever standard the export then picks.
    func testARealSingleReelImportIsAPackageFileUntilItIsTakenOver() throws {
        for standard in [DCPStandard.smpte, .interop] {
            let store = try importedStore(try writePackage(standard: standard, reels: 1))
            let source = try XCTUnwrap(store.project.subtitleSources.first)
            let composition = store.project.compositions[0]
            let filePath = try XCTUnwrap(composition.reels[0].subtitle?.filePath)

            let before = try target(source.id, store)
            XCTAssertEqual(before.carriage, .packageFile([
                .init(compositionID: composition.uuid, reelIndex: 0, path: filePath)]),
                           "\(standard)")
            XCTAssertNil(before.blocker, "\(standard): one reel, from its start, every cue inside")

            let slot = try XCTUnwrap(before.slotToTakeOver)
            store.assign(sourceID: source.id, toReel: slot.reelIndex, of: slot.compositionID)
            XCTAssertEqual(try target(source.id, store).carriage, .authored, "\(standard)")

            let taken = store.project.compositions[0]
            for exportedAs in [DCPStandard.smpte, .interop] {
                XCTAssertEqual(
                    DCPReelSubtitleCarriage.decide(reel: taken.reels[0], of: taken, in: store.project,
                                                   standard: exportedAs,
                                                   loadedTrackIDs: Set(store.allTracks().keys)),
                    .projectTrack(source.id),
                    "\(standard) import exported as \(exportedAs)")
            }
        }
    }

    /// The premise the whole target rests on, on a real package: the reader
    /// re-points every reel of a multi-reel composition at its parsed track,
    /// so nothing there is a file waiting to be taken over.
    func testARealMultiReelImportIsAuthoredReelByReel() throws {
        let store = try importedStore(try writePackage(standard: .smpte, reels: 3))
        let composition = store.project.compositions[0]
        XCTAssertEqual(composition.reels.count, 3)
        let inReelOrder = try composition.reels.map { try XCTUnwrap($0.subtitle?.sourceTrackID) }
        XCTAssertEqual(Set(inReelOrder), Set(store.project.subtitleSources.map(\.id)))

        for (index, id) in inReelOrder.enumerated() {
            let target = try target(id, store)
            XCTAssertEqual(target.carriage, .authored, "reel \(index + 1)")
            XCTAssertNil(target.blocker, "reel \(index + 1)")
            XCTAssertEqual(target.siblingIDs, inReelOrder.filter { $0 != id }, "reel \(index + 1)")
        }
    }
}
