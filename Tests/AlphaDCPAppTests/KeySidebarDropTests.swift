import XCTest
@testable import AlphaDCPApp
@testable import AlphaDCPKit

/// The drag payloads of the address book sidebar, and what a drop — or the
/// "Move to" command that does the same thing — does to the library. All on a
/// throwaway store; nothing here touches the real address book.
@MainActor
final class KeySidebarDropTests: XCTestCase {

    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("KeySidebarDropTests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func makeStore() -> KeyLibraryStore {
        KeyLibraryStore(root: root, station: "Station A")
    }

    private func device(_ name: String, _ cn: String = "SM.Doremi.IMB-1") -> KeyDevice {
        KeyDevice(name: name, certificateFile: "\(UUID().uuidString).pem", originalFilename: "x.pem",
                  certificate: CertificateInfo(commonName: cn, organization: nil, dnQualifier: nil,
                                               thumbprint: UUID().uuidString,
                                               notBefore: nil, notAfter: nil))
    }

    // MARK: Payloads

    func testPayloadsRoundTrip() {
        let a = UUID(), b = UUID(), site = UUID()
        for payload in [KeyDragPayload.sites([a, b]), .folders([a]), .devices(site: site, ids: [a, b])] {
            XCTAssertEqual(KeyDragPayload(payload.string), payload)
        }
        XCTAssertTrue(KeyDragPayload.sites([a]).string.hasPrefix("alphadcp-key-site:"))
        XCTAssertTrue(KeyDragPayload.folders([a]).string.hasPrefix("alphadcp-key-folder:"))
        XCTAssertEqual(KeyDragPayload.devices(site: site, ids: [a]).string,
                       "alphadcp-key-device:\(site.uuidString)/\(a.uuidString)")
    }

    func testForeignPayloadsAreRefused() {
        let id = UUID().uuidString
        for text in ["", "Prisma", id, "file:///tmp/x.pem", "alphadcp-key-site:", "alphadcp-key-site:nope",
                     "alphadcp-key-site:\(id),nope", "alphadcp-key-folder:\(id)x",
                     "alphadcp-key-device:\(id)", "alphadcp-key-device:nope/\(id)",
                     "alphadcp-key-cinema:\(id)"] {
            XCTAssertNil(KeyDragPayload(text), text)
        }
    }

    // MARK: Drops

    func testSitesDroppedOnAFolderOfTheOtherCategoryChangeCategory() throws {
        let store = makeStore()
        let prisma = KeySite(name: "Prisma"), folio = KeySite(name: "Folio")
        try store.upsert(prisma)
        try store.upsert(folio)
        let labs = try store.createFolder(name: "Distributors", kind: .facility)

        let moved = try KeyDrop.perform(.sites([prisma.id, folio.id]), on: .folder(labs.id), store: store)

        XCTAssertEqual(moved, 2)
        for id in [prisma.id, folio.id] {
            XCTAssertEqual(store.library.site(id: id)?.kind, .facility)
            XCTAssertEqual(store.library.site(id: id)?.folderID, labs.id)
        }
    }

    func testSitesDroppedOnACategoryHeaderLeaveTheirFolder() throws {
        let store = makeStore()
        let paris = try store.createFolder(name: "Paris", kind: .cinema)
        let prisma = KeySite(name: "Prisma", folderID: paris.id)
        try store.upsert(prisma)

        try KeyDrop.perform(.sites([prisma.id]), on: .category(.cinema), store: store)

        XCTAssertNil(store.library.site(id: prisma.id)?.folderID)
        XCTAssertEqual(store.library.site(id: prisma.id)?.kind, .cinema)
    }

    func testAFolderCannotBeDroppedIntoItselfOrItsSubfolder() throws {
        let store = makeStore()
        let outer = try store.createFolder(name: "Outer", kind: .cinema)
        let inner = try store.createFolder(name: "Inner", kind: .cinema, parentID: outer.id)

        XCTAssertFalse(KeyDrop.accepts(.folders([outer.id]), on: .folder(outer.id), in: store.library))
        XCTAssertFalse(KeyDrop.accepts(.folders([outer.id]), on: .folder(inner.id), in: store.library))
        XCTAssertEqual(try KeyDrop.perform(.folders([outer.id]), on: .folder(inner.id), store: store), 0)
        XCTAssertEqual(store.library.folder(id: inner.id)?.parentID, outer.id)
        XCTAssertNil(store.library.folder(id: outer.id)?.parentID)
    }

    func testDraggingAFolderWithItsSubfolderKeepsThemNested() throws {
        let store = makeStore()
        let outer = try store.createFolder(name: "Outer", kind: .cinema)
        let inner = try store.createFolder(name: "Inner", kind: .cinema, parentID: outer.id)
        let target = try store.createFolder(name: "Target", kind: .facility)

        let moved = try KeyDrop.perform(.folders([inner.id, outer.id]), on: .folder(target.id), store: store)

        XCTAssertEqual(moved, 1)
        XCTAssertEqual(store.library.folder(id: outer.id)?.parentID, target.id)
        XCTAssertEqual(store.library.folder(id: inner.id)?.parentID, outer.id)
        XCTAssertEqual(store.library.folder(id: inner.id)?.kind, .facility)
    }

    func testDevicesDroppedOnAnotherSiteMoveThere() throws {
        let store = makeStore()
        let one = device("Salle 1"), two = device("Salle 2")
        let prisma = KeySite(name: "Prisma", devices: [one, two])
        let annex = KeySite(name: "Prisma Annex")
        try store.upsert(prisma)
        try store.upsert(annex)

        XCTAssertFalse(KeyDrop.accepts(.devices(site: prisma.id, ids: [two.id]), on: .site(prisma.id),
                                       in: store.library))
        let moved = try KeyDrop.perform(.devices(site: prisma.id, ids: [two.id]), on: .site(annex.id), store: store)

        XCTAssertEqual(moved, 1)
        XCTAssertEqual(store.library.site(id: prisma.id)?.devices.map(\.id), [one.id])
        XCTAssertEqual(store.library.site(id: annex.id)?.devices.map(\.id), [two.id])
    }

    func testPayloadsGoOnlyWhereTheyBelong() throws {
        let store = makeStore()
        let prisma = KeySite(name: "Prisma", devices: [device("Salle 1")])
        try store.upsert(prisma)
        let folder = try store.createFolder(name: "Paris", kind: .cinema)
        let lib = store.library

        // Sites and folders never go onto a site; screens never go into a folder.
        XCTAssertFalse(KeyDrop.accepts(.sites([prisma.id]), on: .site(prisma.id), in: lib))
        XCTAssertFalse(KeyDrop.accepts(.folders([folder.id]), on: .site(prisma.id), in: lib))
        XCTAssertFalse(KeyDrop.accepts(.devices(site: prisma.id, ids: [prisma.devices[0].id]),
                                       on: .folder(folder.id), in: lib))
        // Ids that are not in the library are not a move.
        XCTAssertFalse(KeyDrop.accepts(.sites([UUID()]), on: .category(.facility), in: lib))
        XCTAssertFalse(KeyDrop.accepts(.sites([prisma.id]), on: .folder(UUID()), in: lib))
    }

    // MARK: Expansion

    func testExpansionStateSurvivesAndIgnoresJunk() {
        let a = UUID(), b = UUID()
        let text = KeySidebarExpansion.encode([a, b])
        XCTAssertEqual(KeySidebarExpansion.decode(text), [a, b])
        XCTAssertEqual(KeySidebarExpansion.decode(text + ",not-an-id,,"), [a, b])
        XCTAssertEqual(KeySidebarExpansion.decode(""), [])
    }

    // MARK: The model's sync controller

    func testAThrowawayStoreNeverGetsTheStationsSharedFolder() {
        let keys = KeyManagementModel(store: makeStore())
        XCTAssertFalse(keys.sync === KeyLibrarySyncController.shared)
        XCTAssertNil(keys.sync.sharedFolder)
        XCTAssertFalse(keys.sync.isEnabled)
        XCTAssertEqual(keys.sync.status, .off)
    }

    func testStatusLines() {
        let folder = URL(fileURLWithPath: "/Volumes/Keys/Library", isDirectory: true)
        typealias P = KeyLibrarySyncController.Presentation
        XCTAssertTrue(P(.unreachable(folder.path), folder: folder).text.contains("unreachable"))
        XCTAssertTrue(P(.synced(Date(), .init()), folder: folder).text.contains("/Volumes/Keys/Library"))
        XCTAssertTrue(P(.failed("disk full"), folder: folder).text.contains("disk full"))
        XCTAssertNotEqual(P(.off, folder: nil).symbol, P(.syncing, folder: folder).symbol)
    }
}
