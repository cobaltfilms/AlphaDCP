import XCTest
import AlphaSubCore
import AlphaSubDCPRead
import AlphaSubDCPNaming
@testable import AlphaDCPApp
@testable import AlphaDCPKit

/// Where the helper's presets come from, what happens when the chosen
/// folder is away, and what Use stores from a studio or facility preset.
@MainActor
final class NamingPresetsModelTests: XCTestCase {

    private var root: URL!
    private var defaults: UserDefaults!
    private var suite: String!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("NamingPresetsModelTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        suite = "NamingPresetsModelTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }

    private func makeModel() -> NamingPresetsModel {
        NamingPresetsModel(defaults: defaults, defaultFolder: root.appendingPathComponent("Local", isDirectory: true))
    }

    private let lab = NamingPreset(code: "FAC", description: "Example Mastering Lab")

    func testPresetsAreKeptOnThisMacByDefault() async {
        let model = makeModel()
        await model.reload()
        XCTAssertEqual(model.status, .local)
        XCTAssertTrue(FileManager.default.fileExists(atPath: model.defaultFolder.path), "created")
        let saved = await model.add(lab, to: .facility)
        XCTAssertTrue(saved)
        XCTAssertEqual(try NamingPresets.read(.facility, in: model.defaultFolder), [lab])
    }

    /// A shared folder that goes away: the presets last read from it are
    /// offered, read-only, and said so; nothing is written.
    func testAnUnreachableSharedFolderIsReadOnlyWithThePresetsLastRead() async throws {
        let share = root.appendingPathComponent("Share", isDirectory: true)
        try FileManager.default.createDirectory(at: share, withIntermediateDirectories: true)
        try NamingPresets.write([lab], to: .facility, in: share, readBefore: [])

        let model = makeModel()
        await model.useFolder(share)
        XCTAssertEqual(defaults.string(forKey: NamingPresetsModel.Keys.folderPath), share.path)
        XCTAssertEqual(model.status, .shared)
        XCTAssertEqual(model.presets(.facility), [lab])

        try FileManager.default.removeItem(at: share)      // the share is unmounted
        let again = makeModel()                             // the next launch
        XCTAssertEqual(again.chosenFolder?.path, share.path)
        await again.reload()
        XCTAssertEqual(again.status, .unreachable)
        XCTAssertEqual(try NamingPresets.read(.facility, in: again.cacheFolder), [lab], "the copy is kept")
        XCTAssertTrue(again.isReadOnly)
        XCTAssertEqual(again.presets(.facility), [lab], "the copy last read")
        let saved = await again.add(NamingPreset(code: "NEW"), to: .facility)
        XCTAssertFalse(saved)
        XCTAssertFalse(again.statusText.isEmpty)

        await again.useFolder(nil)
        XCTAssertNil(defaults.string(forKey: NamingPresetsModel.Keys.folderPath))
        XCTAssertEqual(again.status, .local)
    }

    /// A draft built from A, B; another station adds C; a reload finishes
    /// while the draft is edited; the draft deletes B and is saved: A, C —
    /// not the draft written whole over C.
    func testManageKeepsWhatAnotherStationAddedWhileTheDraftWasEdited() async throws {
        let model = makeModel()
        await model.reload()
        let a = NamingPreset(code: "AAA"), b = NamingPreset(code: "BBB"), c = NamingPreset(code: "CCC")
        await model.save([a, b], to: .studio)
        var draft = NamingPresetDraft(model.presets(.studio))
        // Station 2.
        try NamingPresets.write([a, b, c], to: .studio, in: model.defaultFolder, readBefore: [a, b])
        draft.delete([draft.rows[1].id])
        await model.reload()                        // finishes while the sheet is open
        draft.reread(model.presets(.studio))        // edited: keeps its base
        XCTAssertEqual(draft.base, [a, b])
        let saved = await model.save(draft.presets, to: .studio, base: draft.base)
        XCTAssertTrue(saved)
        XCTAssertEqual(try NamingPresets.read(.studio, in: model.defaultFolder), [a, c])

        // Not edited, the draft takes the list read again.
        var fresh = NamingPresetDraft([a])
        fresh.reread([a, c])
        XCTAssertEqual(fresh.presets, [a, c])
        XCTAssertEqual(fresh.base, [a, c])
    }

    /// Reads of one folder are one at a time: a second asked while the
    /// first is in flight joins it, and both get its answer.
    func testReadsOfOneFolderAreJoined() async {
        let threads = FolderThreads()
        let gate = DispatchSemaphore(value: 0)
        var answers: [Int] = []
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            threads.read(folder: "/x", work: { gate.wait(); return 7 }, answer: { answers.append($0) })
            threads.read(folder: "/x", work: { 8 }, answer: { answers.append($0); done.resume() })
            XCTAssertEqual(threads.started, 1)
            gate.signal()
        }
        XCTAssertEqual(answers, [7, 7])
    }

    /// Writes to one folder go one at a time: a second Save while the first
    /// hangs on a dead share starts no thread until the first is done.
    func testWritesToOneFolderGoOneAtATime() async {
        let threads = FolderThreads()
        let gate = DispatchSemaphore(value: 0)
        var answers: [Int] = []
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            threads.write(folder: "/x", { gate.wait(); return 1 }, answer: { answers.append($0) })
            threads.write(folder: "/x", { 2 }, answer: { answers.append($0); done.resume() })
            XCTAssertEqual(threads.writesStarted, 1, "the second waits")
            gate.signal()
        }
        XCTAssertEqual(answers, [1, 2])
        XCTAssertEqual(threads.writesStarted, 2)
    }

    // MARK: Use stores what a preset stands for

    func testOnlyAChangedStudioOrFacilityFillsTheMetadata() {
        var opened = ISDCFNameModel().fields
        opened.studio = "ALS"; opened.facility = "ALS"
        let studios = [NamingPreset(code: "STU", description: "Example Distribution")]
        let facilities = [lab, NamingPreset(code: "NOD")]
        func name(_ studio: String, _ facility: String) -> String {
            "AQuietSea_FTR_F-185_EN-XX_BE_51_2K_\(studio)_20261201_\(facility)_SMPTE_OV"
        }
        typealias PM = AlphaDCPModel.PresetMetadata
        XCTAssertEqual(AlphaDCPModel.presetMetadata(opened: opened, accepted: name("STU", "FAC"),
                                                   studios: studios, facilities: facilities),
                       PM(distributor: "Example Distribution", facility: "Example Mastering Lab"))
        XCTAssertEqual(AlphaDCPModel.presetMetadata(opened: opened, accepted: name("ALS", "fac"),
                                                   studios: studios, facilities: facilities),
                       PM(distributor: nil, facility: "Example Mastering Lab"), "studio unchanged")
        XCTAssertEqual(AlphaDCPModel.presetMetadata(opened: opened, accepted: name("XYZ", "NOD"),
                                                   studios: studios, facilities: facilities),
                       PM(distributor: nil, facility: nil), "no preset, no description")
        opened.facility = "FAC"
        XCTAssertEqual(AlphaDCPModel.presetMetadata(opened: opened, accepted: name("ALS", "FAC"),
                                                   studios: studios, facilities: facilities),
                       PM(distributor: nil, facility: nil), "the facility the name already had")
    }

    /// Said before Use: only a value the preset would change. A Distributor
    /// typed in the Metadata tab is not replaced unseen.
    func testWhatIsSaidBeforeUseIsOnlyWhatChanges() {
        var stored = DCPCPLMetadata()
        stored.distributor = "Typed Distribution"
        stored.facility = "Example Mastering Lab"
        let fill = AlphaDCPModel.PresetMetadata(distributor: "Example Distribution",
                                                facility: "Example Mastering Lab")
        XCTAssertEqual(fill.changing(stored),
                       AlphaDCPModel.PresetMetadata(distributor: "Example Distribution", facility: nil))
        XCTAssertEqual(AlphaDCPModel.PresetMetadata().changing(stored), AlphaDCPModel.PresetMetadata())
    }

    func testUseStoresThePresetsDescriptionInTheSameUndoStep() async {
        let presets = makeModel()
        await presets.reload()
        await presets.add(lab, to: .facility)
        let model = AlphaDCPModel()
        model.namingPresets = presets
        model.createProject(title: "A Quiet Sea", profile: .smpteBv21, fps: 25)
        let title = "AQuietSea_FTR_F-185_EN-XX_BE_51_2K_ALS_20261201_ALS_SMPTE_OV"
        model.document!.dcpCompositions = [DCPComposition(standard: .smpte, title: title)]
        let id = model.store!.project.compositions[0].uuid
        let before = model.store!.project.cplMetadata(for: id)

        model.openNamingHelper(for: .composition(id))
        model.naming.facility = "FAC"
        let name = ExportNaming.helperName(for: model.store!.project.compositions[0], naming: model.naming,
                                           standard: .smpte, packageType: "OV", tracks: [])
        model.useNamingResult(name, for: model.namingRequest!)
        let after = model.store!.project.cplMetadata(for: id)
        XCTAssertEqual(after.facility, "Example Mastering Lab")
        XCTAssertEqual(after.distributor, before.distributor, "the studio was not changed")
        model.undo()
        XCTAssertEqual(model.store!.project.compositions[0].title, title)
        XCTAssertEqual(model.store!.project.cplMetadata(for: id).facility, before.facility, "one step")
    }
}
