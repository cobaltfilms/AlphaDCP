import XCTest
@testable import AlphaDCPKit

/// Categories, folders, and moving things between them: the invariants that
/// keep a site findable whatever was done to the folders around it, and the
/// stamps every change carries for a library shared between stations.
@MainActor
final class KeyFolderTests: XCTestCase {

    private var work: URL!
    private var clock = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUpWithError() throws {
        work = FileManager.default.temporaryDirectory
            .appendingPathComponent("KeyFolderTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: work)
    }

    private func makeStore(station: String = "Station A") -> KeyLibraryStore {
        let store = KeyLibraryStore(root: work.appendingPathComponent("lib"), station: station)
        store.now = { [unowned self] in self.clock }
        return store
    }

    /// A device as an import names it: after the folder its certificate lay
    /// in (`file` "cert.pem"), or after its file when it lay loose — pass
    /// `file: "<name>.pem"` for that.
    private func device(_ name: String, cn: String = "SM PR.Barco-ICMP.0000000001",
                        file: String = "cert.pem") -> KeyDevice {
        KeyDevice(name: name, certificateFile: "\(UUID().uuidString).pem", originalFilename: file,
                  certificate: CertificateInfo(commonName: cn, thumbprint: UUID().uuidString))
    }

    @discardableResult
    private func site(_ store: KeyLibraryStore, _ name: String, kind: KeySite.Kind = .cinema,
                      folder: UUID? = nil, devices: [KeyDevice] = []) throws -> KeySite {
        let s = KeySite(kind: kind, name: name, devices: devices, folderID: folder)
        try store.upsert(s)
        return try XCTUnwrap(store.library.site(id: s.id))
    }

    // MARK: Format

    func testALibraryFrom131OpensWithEverythingAtTheRootAndUnstamped() throws {
        let json = """
        {"formatVersion":1,
         "sites":[{"id":"\(UUID().uuidString)","kind":"facility","name":"Lab","devices":[]}],
         "receivedDKDMs":[{"id":"\(UUID().uuidString)","file":"a.xml","originalFilename":"a.xml",
           "contentTitle":"Film","cplID":"\(UUID().uuidString)","notBefore":"2026-01-01T00:00:00Z",
           "notAfter":"2026-02-01T00:00:00Z","keyCount":2,"recipientSubject":"CN=us",
           "received":"2026-01-01T00:00:00Z","contentHash":"abc"}],
         "history":[{"id":"\(UUID().uuidString)","issued":"2026-01-02T00:00:00Z","kind":"kdm",
           "contentTitle":"Film","sourceName":"a.xml","siteName":"Prisma","deviceName":"Salle 1",
           "notBefore":"2026-01-02T00:00:00Z","notAfter":"2026-01-09T00:00:00Z","files":[]}]}
        """
        let lib = try KeyLibraryStore.decoder.decode(KeyLibrary.self, from: Data(json.utf8))
        XCTAssertTrue(lib.folders.isEmpty)
        XCTAssertNil(lib.sites[0].folderID)
        XCTAssertEqual(lib.sites[0].updatedAt, .distantPast)
        XCTAssertEqual(lib.sites[0].updatedBy, "")
        XCTAssertEqual(lib.receivedDKDMs[0].updatedAt, .distantPast)
        XCTAssertEqual(lib.history[0].updatedBy, "")
    }

    func testFoldersAndStampsSurviveARoundTrip() throws {
        let store = makeStore()
        let folder = try store.createFolder(name: "Belgium", kind: .cinema)
        try site(store, "Prisma", folder: folder.id)

        let reopened = KeyLibraryStore(root: store.root, station: "Station B")
        XCTAssertEqual(reopened.library, store.library)
        XCTAssertEqual(reopened.library.sites[0].folderID, folder.id)
        XCTAssertEqual(reopened.library.folders[0].updatedBy, "Station A")
    }

    func testAFolderMissingNewerFieldsStillOpens() throws {
        let json = #"{"id":"\#(UUID().uuidString)","name":"Circuit"}"#
        let folder = try KeyLibraryStore.decoder.decode(KeyFolder.self, from: Data(json.utf8))
        XCTAssertEqual(folder.kind, .cinema)
        XCTAssertNil(folder.parentID)
        XCTAssertEqual(folder.updatedAt, .distantPast)
    }

    // MARK: Stamps

    func testEveryChangeIsStampedAndNothingElseIs() throws {
        let store = makeStore()
        let prisma = try site(store, "Prisma")
        let folio = try site(store, "Folio")
        XCTAssertEqual(prisma.updatedAt, clock)
        XCTAssertEqual(prisma.updatedBy, "Station A")

        clock = clock.addingTimeInterval(60)
        var edited = prisma
        edited.city = "Bruxelles"
        try store.upsert(edited)

        XCTAssertEqual(store.library.site(id: prisma.id)?.updatedAt, clock)
        XCTAssertEqual(store.library.site(id: folio.id)?.updatedAt, folio.updatedAt,
                       "a record nobody touched keeps its stamp")
    }

    func testFoldersHistoryAndDKDMsAreStampedToo() throws {
        let store = makeStore(station: "Booth Mac")
        let folder = try store.createFolder(name: "France", kind: .cinema)
        XCTAssertEqual(folder.updatedBy, "Booth Mac")
        XCTAssertEqual(folder.updatedAt, clock)

        try store.record([IssuedKeyRecord(kind: .kdm, contentTitle: "Film", sourceName: "dkdm",
                                          siteName: "Prisma", deviceName: "Salle 1",
                                          notBefore: clock, notAfter: clock, files: [])])
        XCTAssertEqual(store.library.history[0].updatedBy, "Booth Mac")

        clock = clock.addingTimeInterval(5)
        try store.markEmailed([store.library.history[0].id], at: clock)
        XCTAssertEqual(store.library.history[0].updatedAt, clock)
    }

    // MARK: Creating and renaming

    func testAFolderInsideAnotherTakesItsCategory() throws {
        let store = makeStore()
        let labs = try store.createFolder(name: "Labs FR", kind: .facility)
        let inside = try store.createFolder(name: "Paris", kind: .cinema, parentID: labs.id)
        XCTAssertEqual(inside.kind, .facility)
        XCTAssertEqual(inside.parentID, labs.id)
        XCTAssertThrowsError(try store.createFolder(name: "x", kind: .cinema, parentID: UUID()))
    }

    func testRenamingIgnoresAnEmptyName() throws {
        let store = makeStore()
        let folder = try store.createFolder(name: "  ", kind: .cinema)
        XCTAssertFalse(folder.name.isEmpty)
        try store.renameFolder(id: folder.id, to: "Cinéma A")
        try store.renameFolder(id: folder.id, to: "   ")
        XCTAssertEqual(store.library.folder(id: folder.id)?.name, "Cinéma A")
    }

    // MARK: Moving folders

    func testMovingAFolderToTheOtherCategoryTakesEverythingInsideAlong() throws {
        let store = makeStore()
        let outer = try store.createFolder(name: "Circuit", kind: .cinema)
        let inner = try store.createFolder(name: "North", kind: .cinema, parentID: outer.id)
        let a = try site(store, "A", folder: outer.id)
        let b = try site(store, "B", folder: inner.id)
        let outside = try site(store, "Outside")

        try store.moveFolder(id: outer.id, toParent: nil, kind: .facility)

        let lib = store.library
        XCTAssertEqual(lib.folder(id: outer.id)?.kind, .facility)
        XCTAssertEqual(lib.folder(id: inner.id)?.kind, .facility)
        XCTAssertEqual(lib.site(id: a.id)?.kind, .facility)
        XCTAssertEqual(lib.site(id: b.id)?.kind, .facility)
        XCTAssertEqual(lib.site(id: b.id)?.folderID, inner.id, "still filed where it was")
        XCTAssertEqual(lib.site(id: outside.id)?.kind, .cinema)
        XCTAssertEqual(lib.tree(kind: .facility).map(\.id), [outer.id])
    }

    func testMovingUnderAParentTakesTheParentsCategory() throws {
        let store = makeStore()
        let labs = try store.createFolder(name: "Labs", kind: .facility)
        let cinemas = try store.createFolder(name: "Cinemas", kind: .cinema)
        let s = try site(store, "Was a cinema", folder: cinemas.id)

        try store.moveFolder(id: cinemas.id, toParent: labs.id, kind: .cinema)

        XCTAssertEqual(store.library.folder(id: cinemas.id)?.parentID, labs.id)
        XCTAssertEqual(store.library.folder(id: cinemas.id)?.kind, .facility)
        XCTAssertEqual(store.library.site(id: s.id)?.kind, .facility)
    }

    func testAFolderCannotGoInsideItself() throws {
        let store = makeStore()
        let a = try store.createFolder(name: "A", kind: .cinema)
        let b = try store.createFolder(name: "B", kind: .cinema, parentID: a.id)
        let c = try store.createFolder(name: "C", kind: .cinema, parentID: b.id)
        let before = store.library

        XCTAssertThrowsError(try store.moveFolder(id: a.id, toParent: a.id, kind: .cinema)) {
            XCTAssertEqual($0 as? KeyLibraryStore.FolderError, .wouldContainItself)
        }
        XCTAssertThrowsError(try store.moveFolder(id: a.id, toParent: c.id, kind: .cinema)) {
            XCTAssertEqual($0 as? KeyLibraryStore.FolderError, .wouldContainItself)
        }
        XCTAssertEqual(store.library, before, "a refused move changes nothing")

        // The other way round is a perfectly good move.
        try store.moveFolder(id: c.id, toParent: nil, kind: .cinema)
        XCTAssertNil(store.library.folder(id: c.id)?.parentID)
    }

    // MARK: Deleting folders

    func testDeletingAFolderMovesWhatItHeldUpOneLevel() throws {
        let store = makeStore()
        let outer = try store.createFolder(name: "Outer", kind: .cinema)
        let doomed = try store.createFolder(name: "Doomed", kind: .cinema, parentID: outer.id)
        let child = try store.createFolder(name: "Child", kind: .cinema, parentID: doomed.id)
        let s = try site(store, "Prisma", folder: doomed.id)

        try store.deleteFolder(id: doomed.id)

        XCTAssertNil(store.library.folder(id: doomed.id))
        XCTAssertEqual(store.library.folder(id: child.id)?.parentID, outer.id)
        XCTAssertEqual(store.library.site(id: s.id)?.folderID, outer.id)
        XCTAssertEqual(store.library.sites.count, 1, "a site is never deleted with its folder")
    }

    func testDeletingSeveralFoldersEmptiesThemIntoWhatStays() throws {
        let store = makeStore()
        let outer = try store.createFolder(name: "Outer", kind: .cinema)
        let middle = try store.createFolder(name: "Middle", kind: .cinema, parentID: outer.id)
        let inner = try store.createFolder(name: "Inner", kind: .cinema, parentID: middle.id)
        let keep = try store.createFolder(name: "Keep", kind: .cinema, parentID: inner.id)
        let other = try store.createFolder(name: "Other", kind: .cinema)
        let a = try site(store, "In middle", folder: middle.id)
        let b = try site(store, "In inner", folder: inner.id)
        let c = try site(store, "In other", folder: other.id)

        try store.deleteFolders([middle.id, inner.id, other.id])

        XCTAssertEqual(Set(store.library.folders.map(\.id)), [outer.id, keep.id])
        XCTAssertEqual(store.library.folder(id: keep.id)?.parentID, outer.id, "past both deleted folders")
        XCTAssertEqual(store.library.site(id: a.id)?.folderID, outer.id)
        XCTAssertEqual(store.library.site(id: b.id)?.folderID, outer.id)
        XCTAssertNil(store.library.site(id: c.id)?.folderID)
        XCTAssertEqual(store.library.sites.count, 3)
    }

    /// Station A moved F into G while station B moved G into F: after the
    /// sync each points at the other, and the tree shows both at the root.
    /// Moving F into G then gives exactly that, and writes no loop.
    func testMovingAFolderOutOfALoopLeftByTwoStationsBreaksTheLoop() throws {
        let store = makeStore()
        var f = KeyFolder(kind: .cinema, name: "F")
        var g = KeyFolder(kind: .cinema, name: "G")
        f.parentID = g.id
        g.parentID = f.id
        // As two passes would leave them on disk.
        try KeyLibraryFiles.ensureLayout(store.root)
        for folder in [f, g] {
            try KeyLibraryFiles.write(folder, root: store.root, encoder: KeyLibraryFiles.makeEncoder())
        }
        store.reload()
        XCTAssertNil(store.library.effectiveParentID(of: f))
        XCTAssertNil(store.library.effectiveParentID(of: g))

        try store.moveFolder(id: f.id, toParent: g.id, kind: .cinema)

        XCTAssertEqual(store.library.folder(id: f.id)?.parentID, g.id)
        XCTAssertNil(store.library.folder(id: g.id)?.parentID, "the link that closed the loop is cut")
        let tree = store.library.tree(kind: .cinema)
        XCTAssertEqual(tree.map(\.id), [g.id])
        XCTAssertEqual(tree.first?.children?.map(\.id), [f.id])
    }

    func testDeletingATopFolderPutsItsSitesAtTheCategoryRoot() throws {
        let store = makeStore()
        let top = try store.createFolder(name: "Top", kind: .facility)
        let s = try site(store, "Lab", kind: .facility, folder: top.id)
        try store.deleteFolder(id: top.id)
        XCTAssertNil(store.library.site(id: s.id)?.folderID)
        XCTAssertEqual(store.library.tree(kind: .facility).compactMap(\.site?.id), [s.id])
    }

    // MARK: The tree

    func testTheTreeListsFoldersThenSitesByNameWithCounts() throws {
        let store = makeStore()
        let b = try store.createFolder(name: "B circuit", kind: .cinema)
        let a = try store.createFolder(name: "A circuit", kind: .cinema)
        let inner = try store.createFolder(name: "Inner", kind: .cinema, parentID: a.id)
        try site(store, "Salle 10")
        try site(store, "Salle 2")
        try site(store, "In A", folder: a.id)
        try site(store, "Deep 1", folder: inner.id)
        try site(store, "Deep 2", folder: inner.id)
        try site(store, "Lab", kind: .facility)

        let tree = store.library.tree(kind: .cinema)

        XCTAssertEqual(tree.map(\.id).prefix(2), [a.id, b.id])
        XCTAssertEqual(tree.dropFirst(2).compactMap(\.site?.name), ["Salle 2", "Salle 10"])
        XCTAssertEqual(tree[0].siteCount, 3, "counts every subfolder")
        XCTAssertEqual(tree[1].siteCount, 0)
        XCTAssertEqual(tree[1].children, [], "an empty folder still shows, with nothing to open")
        XCTAssertEqual(tree[0].children?.first?.id, inner.id)
        XCTAssertEqual(tree[0].children?.first?.children?.first?.path, ["A circuit", "Inner"])
        XCTAssertNil(tree.last?.children, "a site is a leaf")
        XCTAssertEqual(store.library.tree(kind: .facility).count, 1)
        XCTAssertTrue(KeyLibrary().tree(kind: .facility).isEmpty, "an empty category is an empty tree")
    }

    func testASiteInAFolderThatIsGoneShowsAtItsCategoryRoot() throws {
        let store = makeStore()
        let s = try site(store, "Orphan", folder: UUID())
        let tree = store.library.tree(kind: .cinema)
        XCTAssertEqual(tree.compactMap(\.site?.id), [s.id])
        XCTAssertNil(store.library.effectiveFolderID(of: s))
    }

    func testASiteFiledInTheOtherCategorysFolderStillShowsInItsOwn() throws {
        var lib = KeyLibrary()
        let labFolder = KeyFolder(kind: .facility, name: "Labs")
        lib.folders = [labFolder]
        let s = KeySite(kind: .cinema, name: "Misfiled", folderID: labFolder.id)
        lib.sites = [s]
        XCTAssertEqual(lib.tree(kind: .cinema).compactMap(\.site?.id), [s.id])
        XCTAssertEqual(lib.tree(kind: .facility).first?.siteCount, 0)
    }

    /// Two stations each moved one folder into the other; the merge holds a
    /// cycle. Both folders, and what they hold, must still be reachable.
    func testFoldersInsideEachOtherStillShow() {
        var a = KeyFolder(kind: .cinema, name: "A")
        var b = KeyFolder(kind: .cinema, name: "B")
        a.parentID = b.id
        b.parentID = a.id
        let below = KeyFolder(kind: .cinema, name: "Below", parentID: a.id)
        let s = KeySite(name: "In B", folderID: b.id)
        let lib = KeyLibrary(sites: [s], folders: [a, b, below])

        let tree = lib.tree(kind: .cinema)
        XCTAssertEqual(Set(tree.map(\.id)), [a.id, b.id])
        XCTAssertEqual(tree.first { $0.id == a.id }?.children?.map(\.id), [below.id])
        XCTAssertEqual(tree.first { $0.id == b.id }?.children?.compactMap(\.site?.id), [s.id])
    }

    func testASearchListsMatchingSitesFlatWithTheirPath() throws {
        let store = makeStore()
        let be = try store.createFolder(name: "Belgium", kind: .cinema)
        let bxl = try store.createFolder(name: "Brussels", kind: .cinema, parentID: be.id)
        try site(store, "Prisma", folder: bxl.id)
        try site(store, "Prisma Nord")
        try site(store, "Folio", folder: be.id)
        var withScreen = try site(store, "Vérité", folder: be.id)
        withScreen.devices = [device("Salle Prisma")]
        try store.upsert(withScreen)

        let hits = store.library.tree(kind: .cinema, query: " prisma ")

        XCTAssertEqual(hits.compactMap(\.site?.name), ["Prisma", "Prisma Nord", "Vérité"])
        XCTAssertEqual(hits.map(\.path), [["Belgium", "Brussels"], [], ["Belgium"]])
        XCTAssertTrue(hits.allSatisfy { $0.children == nil })
        XCTAssertTrue(store.library.tree(kind: .facility, query: "prisma").isEmpty)
    }

    // MARK: Moving sites

    func testMovingSitesIntoAFolderGivesThemItsCategory() throws {
        let store = makeStore()
        let labs = try store.createFolder(name: "Labs", kind: .facility)
        let a = try site(store, "A")
        let b = try site(store, "B")
        let c = try site(store, "C")

        try store.moveSites([a.id, b.id], toFolder: labs.id, kind: .cinema)

        XCTAssertEqual(store.library.site(id: a.id)?.kind, .facility)
        XCTAssertEqual(store.library.site(id: b.id)?.folderID, labs.id)
        XCTAssertEqual(store.library.site(id: c.id)?.kind, .cinema)

        try store.moveSites([a.id], toFolder: nil, kind: .cinema)
        XCTAssertEqual(store.library.site(id: a.id)?.kind, .cinema)
        XCTAssertNil(store.library.site(id: a.id)?.folderID)

        XCTAssertThrowsError(try store.moveSites([c.id], toFolder: UUID(), kind: .cinema))
    }

    // MARK: Moving devices

    func testDevicesMoveBetweenSitesAndCanStartANewOne() throws {
        let store = makeStore()
        let folder = try store.createFolder(name: "Circuit", kind: .cinema)
        let s1 = device("Salle 1"), s2 = device("Salle 2"), s3 = device("Salle 3")
        let mixed = try site(store, "Mixed", folder: folder.id, devices: [s1, s2, s3])
        let other = try site(store, "Other")

        try store.moveDevices([s2.id], from: mixed.id, to: other.id)
        XCTAssertEqual(store.library.site(id: mixed.id)?.devices.map(\.id), [s1.id, s3.id])
        XCTAssertEqual(store.library.site(id: other.id)?.devices.map(\.id), [s2.id])

        let split = try store.newSite(fromDevices: [s3.id], in: mixed.id, name: "Annexe")
        XCTAssertEqual(split.name, "Annexe")
        XCTAssertEqual(split.kind, .cinema)
        XCTAssertEqual(split.folderID, folder.id, "filed beside the site it came from")
        XCTAssertEqual(split.devices.map(\.id), [s3.id])
        XCTAssertEqual(store.library.site(id: mixed.id)?.devices.map(\.id), [s1.id])

        XCTAssertThrowsError(try store.moveDevices([s1.id], from: mixed.id, to: UUID()))
    }

    // MARK: Split by folder

    func testADistributorsFolderImportedAsOneSiteSplitsIntoCinemas() throws {
        let store = makeStore()
        let folder = try store.createFolder(name: "Imports", kind: .cinema)
        let loose = device("Loose", file: "Loose.pem")
        let devices = [
            device("20260429_CXB/Salle 1"), device("20260429_CXB/Salle 2"),
            device("Studio/Mastering", cn: "MDA MDI SM.Clipster.100000001"),
            loose,
        ]
        let original = try site(store, "Distributor CERTS", folder: folder.id, devices: devices)
        let history = IssuedKeyRecord(kind: .kdm, contentTitle: "Film", sourceName: "dkdm",
                                      siteID: original.id, deviceID: devices[0].id,
                                      siteName: original.name, deviceName: devices[0].name,
                                      notBefore: clock, notAfter: clock, files: [])
        try store.record([history])

        let created = try store.splitByFolder(siteID: original.id)

        XCTAssertEqual(created.map(\.name), ["CXB", "Studio"])
        let firstCinema = created[0], studio = created[1]
        XCTAssertEqual(firstCinema.devices.map(\.name), ["Salle 1", "Salle 2"])
        XCTAssertEqual(firstCinema.devices.map(\.id), [devices[0].id, devices[1].id], "the same devices, renamed")
        XCTAssertEqual(firstCinema.kind, .cinema)
        XCTAssertEqual(firstCinema.folderID, folder.id)
        XCTAssertEqual(firstCinema.notes, "Certificates received 2026-04-29")
        XCTAssertEqual(studio.kind, .facility, "classified on the way out")
        XCTAssertNil(studio.folderID, "a lab cannot stay in a cinema folder")
        XCTAssertEqual(store.library.site(id: original.id)?.devices.map(\.id), [loose.id])
        XCTAssertEqual(store.library.history.count, 1)
        XCTAssertEqual(store.library.history[0].deviceName, "20260429_CXB/Salle 1",
                       "the history keeps the names as issued")
    }

    func testASiteLeftEmptyBySplittingIsRemoved() throws {
        let store = makeStore()
        let original = try site(store, "All", devices: [device("A/1"), device("B/1")])
        let created = try store.splitByFolder(siteID: original.id)
        XCTAssertEqual(created.count, 2)
        XCTAssertNil(store.library.site(id: original.id))
        XCTAssertEqual(store.library.sites.count, 2)
    }

    /// Dist/Cinema A/cert.pem, Dist/Cinema B/cert.pem, Dist/Cinema C/Salle 1/
    /// cert.pem, imported as one site: two of the three cinemas have no "/"
    /// in their device name, since their certificate lay straight in the
    /// cinema's folder. They are cinemas all the same.
    func testSingleScreenCinemasSplitOffToo() throws {
        let store = makeStore()
        let a = device("Cinema A"), b = device("Cinema B"), c = device("Cinema C/Salle 1")
        let original = try site(store, "Dist", devices: [a, b, c])

        let created = try store.splitByFolder(siteID: original.id)

        XCTAssertEqual(created.map(\.name), ["Cinema A", "Cinema B", "Cinema C"])
        XCTAssertEqual(created.map { $0.devices.map(\.id) }, [[a.id], [b.id], [c.id]])
        XCTAssertEqual(created[2].devices.map(\.name), ["Salle 1"])
        XCTAssertNil(store.library.site(id: original.id), "nothing left: the distributor's site goes")
    }

    func testAFolderOfSingleScreenCinemasIsOfferedASplit() throws {
        // Not one "/" in the whole site.
        let cinemas = KeySite(name: "Dist", devices: [device("Cinema A"), device("Cinema B")])
        XCTAssertEqual(cinemas.splitGroups().map(\.name), ["Cinema A", "Cinema B"])

        // A cinema's own screens, and certificates chosen as files, are not.
        let screens = KeySite(name: "Prisma", devices: [device("Salle 1"), device("Projector")])
        XCTAssertEqual(screens.splitGroups(), [])
        let files = KeySite(name: "Prisma", devices: [device("barco-123", file: "barco-123.pem"),
                                                      device("ims-456", file: "ims-456.pem")])
        XCTAssertEqual(files.splitGroups(), [])
    }

    /// What the operator set on the distributor's site was set for the
    /// whole delivery; the cinemas made from it keep it.
    func testSplittingKeepsLanguageAddressAndNotes() throws {
        let store = makeStore()
        var original = KeySite(name: "Distributeur", city: "Lyon", country: "France",
                               email: "bookings@distributeur.example", languageCode: "fr",
                               notes: "Envoyer avant jeudi",
                               devices: [device("20260429_Alpha/Salle 1"), device("Beta/Salle 1")])
        try store.upsert(original)
        original = try XCTUnwrap(store.library.site(id: original.id))

        let created = try store.splitByFolder(siteID: original.id)

        XCTAssertEqual(created.count, 2)
        for site in created {
            XCTAssertEqual(site.languageCode, "fr", site.name)
            XCTAssertEqual(site.country, "France", site.name)
            XCTAssertEqual(site.city, "Lyon", site.name)
            XCTAssertEqual(site.email, "bookings@distributeur.example", site.name)
        }
        let alpha = try XCTUnwrap(created.first { $0.name == "Alpha" })
        XCTAssertEqual(alpha.notes, "Certificates received 2026-04-29\nEnvoyer avant jeudi")
        XCTAssertEqual(created.first { $0.name == "Beta" }?.notes, "Envoyer avant jeudi")
        XCTAssertNil(store.library.site(id: original.id))
    }

    /// CERTS/Salle 1/Projecteur, CERTS/Salle 1/Serveur, CERTS/Salle 2/
    /// Projecteur: one cinema with a folder per device. The import read it
    /// as one site; Split by Folder must not offer to make each screen a
    /// cinema.
    func testScreenFoldersWithAFolderPerDeviceAreNotOfferedASplit() throws {
        let cinema = KeySite(name: "Prisma", devices: [device("Salle 1/Projecteur"), device("Salle 1/Serveur"),
                                                       device("Salle 2/Projecteur")])
        XCTAssertEqual(cinema.splitGroups(), [])

        // Nor the cinema a distributor's split made, whose screens kept
        // their device folders.
        let store = makeStore()
        let dist = try site(store, "Dist", devices: [device("Cinema A/Salle 1/Projector"),
                                                     device("Cinema A/Salle 2/Projector"),
                                                     device("Cinema B/Salle 1/Projector")])
        let created = try store.splitByFolder(siteID: dist.id)
        let cinemaA = try XCTUnwrap(created.first { $0.name == "Cinema A" })
        XCTAssertEqual(cinemaA.devices.map(\.name).sorted(), ["Salle 1/Projector", "Salle 2/Projector"])
        XCTAssertEqual(cinemaA.splitGroups(), [])
    }

    /// The folder "Cinema X" holding only "CERTS/<screens>": one site whose
    /// devices all start with "CERTS/". Splitting it would only replace the
    /// cinema with a site called "CERTS".
    func testAWrapperFolderAroundEveryDeviceIsLookedThrough() throws {
        let wrapped = KeySite(name: "Cinema X", devices: [device("CERTS/Salle 1"), device("CERTS/Salle 2")])
        XCTAssertEqual(wrapped.splitGroups(), [])

        // A distributor's delivery wrapped the same way splits into its
        // cinemas, not into one site called "Cinemas".
        let store = makeStore()
        let dist = try site(store, "Distrib", devices: [device("Cinemas/Cinema A/Salle 1"),
                                                        device("Cinemas/Cinema B/Salle 1"),
                                                        device("Cinemas/Cinema B/Salle 2")])
        let created = try store.splitByFolder(siteID: dist.id)
        XCTAssertEqual(created.map(\.name), ["Cinema A", "Cinema B"])
        XCTAssertEqual(created[1].devices.map(\.name), ["Salle 1", "Salle 2"])
        XCTAssertNil(store.library.site(id: dist.id))
    }

    /// A split that would move every device into one new site is not one.
    func testASingleGroupTakingEverythingIsNotOffered() {
        let one = KeySite(name: "Prisma", devices: [device("Prisma/Salle 1"), device("Prisma/Salle 2")])
        XCTAssertEqual(one.splitGroups(), [])
    }

    func testASiteWithoutPathsDoesNotSplit() throws {
        let store = makeStore()
        let original = try site(store, "Prisma", devices: [device("Salle 1")])
        XCTAssertEqual(try store.splitByFolder(siteID: original.id), [])
        XCTAssertEqual(store.library.site(id: original.id)?.devices.count, 1)
    }

    // MARK: Classify Automatically

    func testClassifyMovesOnlyTheSitesInTheWrongCategory() throws {
        let store = makeStore()
        let folder = try store.createFolder(name: "Hand-filed", kind: .cinema)
        let lab = try site(store, "Actually a lab", folder: folder.id,
                           devices: [device("x", cn: "CS.gridlab.smpte-430-2.LEAF")])
        let cinema = try site(store, "Cinema", folder: folder.id,
                              devices: [device("x", cn: "SM.Sony.XCT-M10.2200001")])
        let unknown = try site(store, "Unknown", kind: .facility,
                               devices: [device("x", cn: "Projector 1")])
        let untouched = try site(store, "Not selected",
                                 devices: [device("x", cn: "CS.kdmservice0-kdomain-arch")])

        let moved = try store.classifyAutomatically([lab.id, cinema.id, unknown.id])

        XCTAssertEqual(moved, 1)
        XCTAssertEqual(store.library.site(id: lab.id)?.kind, .facility)
        XCTAssertNil(store.library.site(id: lab.id)?.folderID)
        XCTAssertEqual(store.library.site(id: cinema.id)?.folderID, folder.id, "agreed with: stays put")
        XCTAssertEqual(store.library.site(id: unknown.id)?.kind, .facility, "no verdict: stays put")
        XCTAssertEqual(store.library.site(id: untouched.id)?.kind, .cinema, "only the selection")
        XCTAssertEqual(store.library.site(id: cinema.id)?.updatedAt, cinema.updatedAt)
    }
}
