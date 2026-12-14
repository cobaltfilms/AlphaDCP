import XCTest
@testable import AlphaDCPKit

/// Narrowing the recipients of an issue: what a booker types finds the
/// screens, and nothing typed ever changes which screens receive a key.
final class KeyRecipientFilterTests: XCTestCase {

    private func device(_ name: String, cn: String = "SM PR.Barco-ICMP.0000000001",
                        org: String? = nil, file: String = "cert.pem") -> KeyDevice {
        KeyDevice(name: name, certificateFile: "\(UUID().uuidString).pem", originalFilename: file,
                  certificate: CertificateInfo(commonName: cn, organization: org,
                                               thumbprint: UUID().uuidString))
    }

    private var belgium = KeyFolder(kind: .cinema, name: "Belgique")
    private lazy var circuitA = KeyFolder(kind: .cinema, name: "Cinéma A", parentID: belgium.id)
    private var labs = KeyFolder(kind: .facility, name: "Labos")

    private lazy var cinemaA = KeySite(name: "Cinema A Étangville", city: "Étangville", country: "BE", devices: [
        device("Salle 1", cn: "SM.DOLBY.IMS3000-111111"),
        device("Salle 2", cn: "LE SPB MD SM.DolbyCinema.CAT745-222222"),
        device("Salle 3", cn: "SM PR.Barco-ICMP.333333"),
    ], folderID: circuitA.id)
    private lazy var prisma = KeySite(name: "Prisma", city: "Bruxelles", devices: [
        device("Salle 3", cn: "SM.GDC.SX-3000.A44444"),
    ], folderID: belgium.id)
    private lazy var tilleuls = KeySite(name: "Les Tilleuls — Rivière", city: "Étangville", devices: [
        device("Grande salle", cn: "SM.Doremi.IMB-555555", org: "DC2.SMPTE.DOREMI.COM"),
    ])
    private lazy var empty = KeySite(name: "Sans certificat", city: "Étangville")
    private lazy var lab = KeySite(kind: .facility, name: "Labo Cinéma", city: "Paris", devices: [
        device("Clipster", cn: "CS.DVS.CLIPSTER-1"),
    ], folderID: labs.id)

    private lazy var library = KeyLibrary(sites: [prisma, cinemaA, lab, empty, tilleuls],
                                          folders: [belgium, circuitA, labs])

    private func names(_ groups: [KeyRecipientGroup]) -> [String] {
        groups.map { "\($0.site.name): \($0.devices.map(\.name).joined(separator: ", "))" }
    }

    func testWithoutAFilterEverySiteHoldingACertificateIsListedByName() {
        XCTAssertEqual(names(library.recipients(kind: .cinema)), [
            "Cinema A Étangville: Salle 1, Salle 2, Salle 3",
            "Les Tilleuls — Rivière: Grande salle",
            "Prisma: Salle 3",
        ])
        XCTAssertEqual(names(library.recipients(kind: .facility)), ["Labo Cinéma: Clipster"])
        XCTAssertFalse(KeyRecipientFilter().isActive)
        XCTAssertFalse(KeyRecipientFilter(query: "   ").isActive)
    }

    /// A word the site answers keeps the whole site.
    func testASiteWordKeepsEveryScreenOfTheSite() {
        let shown = library.recipients(kind: .cinema, filter: .init(query: "prisma"))
        XCTAssertEqual(names(shown), ["Prisma: Salle 3"])
    }

    /// "etangville" is typed without its accent, and finds the town of two cinemas.
    func testAccentsAndCapitalsDoNotMatter() {
        let shown = library.recipients(kind: .cinema, filter: .init(query: "ETANGVILLE"))
        XCTAssertEqual(shown.map(\.site.name), ["Cinema A Étangville", "Les Tilleuls — Rivière"])
        XCTAssertEqual(shown.first?.devices.count, 3)
    }

    /// A word only a device answers keeps that device.
    func testADeviceWordKeepsThatDeviceOnly() {
        XCTAssertEqual(names(library.recipients(kind: .cinema, filter: .init(query: "cat745"))),
                       ["Cinema A Étangville: Salle 2"])
        XCTAssertEqual(names(library.recipients(kind: .cinema, filter: .init(query: "salle 3"))),
                       ["Cinema A Étangville: Salle 3", "Prisma: Salle 3"])
        // The organisation on the certificate counts: the make, often.
        XCTAssertEqual(names(library.recipients(kind: .cinema, filter: .init(query: "doremi.com"))),
                       ["Les Tilleuls — Rivière: Grande salle"])
    }

    /// A serial that happens to hold the digit is not the screen of that
    /// number: the words left for a device are looked for together.
    func testAScreenNumberIsNotFoundInAnotherScreensSerial() {
        XCTAssertEqual(names(library.recipients(kind: .cinema, filter: .init(query: "cinema a salle 3"))),
                       ["Cinema A Étangville: Salle 3"])
        // On its own, the digit is a piece of a serial like any other.
        XCTAssertEqual(names(library.recipients(kind: .cinema, filter: .init(query: "cinema a 3"))),
                       ["Cinema A Étangville: Salle 1, Salle 3"])
    }

    /// The cinema, then the screen: each word is answered by the site or, if
    /// not, by the device.
    func testWordsNarrowTogetherInAnyOrder() {
        XCTAssertEqual(names(library.recipients(kind: .cinema, filter: .init(query: "cinema a barco"))),
                       ["Cinema A Étangville: Salle 3"])
        XCTAssertEqual(names(library.recipients(kind: .cinema, filter: .init(query: "barco  cinema a"))),
                       ["Cinema A Étangville: Salle 3"])
        XCTAssertEqual(names(library.recipients(kind: .cinema, filter: .init(query: "prisma barco"))), [])
    }

    /// The folder a site is filed in is something a booker types too.
    func testAFolderNameFindsWhatIsFiledInIt() {
        let shown = library.recipients(kind: .cinema, filter: .init(query: "belgique"))
        XCTAssertEqual(shown.map(\.site.name), ["Cinema A Étangville", "Prisma"])
        XCTAssertEqual(shown.first?.path, ["Belgique", "Cinéma A"])
    }

    func testTheFolderMenuNarrowsToAFolderAndWhatIsBelowIt() {
        XCTAssertEqual(library.recipients(kind: .cinema, filter: .init(folderID: belgium.id)).map(\.site.name),
                       ["Cinema A Étangville", "Prisma"])
        XCTAssertEqual(library.recipients(kind: .cinema, filter: .init(folderID: circuitA.id)).map(\.site.name),
                       ["Cinema A Étangville"])
        XCTAssertEqual(names(library.recipients(kind: .cinema,
                                                filter: .init(query: "salle 3", folderID: belgium.id))),
                       ["Cinema A Étangville: Salle 3", "Prisma: Salle 3"])
    }

    func testTickedOnlyShowsWhatIsTickedAndNothingElse() {
        let ticked: Set<UUID> = [cinemaA.devices[1].id, prisma.devices[0].id]
        XCTAssertEqual(names(library.recipients(kind: .cinema, filter: .init(selectedOnly: true),
                                                selected: ticked)),
                       ["Cinema A Étangville: Salle 2", "Prisma: Salle 3"])
        XCTAssertEqual(names(library.recipients(kind: .cinema, filter: .init(selectedOnly: true))), [])
        // With words as well: ticked AND matching.
        XCTAssertEqual(names(library.recipients(kind: .cinema,
                                                filter: .init(query: "prisma", selectedOnly: true),
                                                selected: ticked)),
                       ["Prisma: Salle 3"])
    }

    /// The other category is never searched: a lab is not a KDM recipient.
    func testACategoryIsSearchedOnItsOwn() {
        XCTAssertEqual(names(library.recipients(kind: .cinema, filter: .init(query: "clipster"))), [])
        XCTAssertEqual(names(library.recipients(kind: .facility, filter: .init(query: "clipster"))),
                       ["Labo Cinéma: Clipster"])
    }

    /// Only folders that lead to a recipient are offered, each by its path.
    func testTheFolderMenuOffersTheFoldersThatHoldARecipient() {
        var lib = library
        lib.folders.append(KeyFolder(kind: .cinema, name: "Vide"))
        let unfiled = KeyFolder(kind: .cinema, name: "Sans certificats")
        lib.folders.append(unfiled)
        lib.sites.append(KeySite(name: "Rien", folderID: unfiled.id))
        XCTAssertEqual(lib.recipientFolders(kind: .cinema).map { $0.path.joined(separator: "/") },
                       ["Belgique", "Belgique/Cinéma A"])
        XCTAssertEqual(lib.recipientFolders(kind: .facility).map { $0.path.joined(separator: "/") },
                       ["Labos"])
        XCTAssertTrue(KeyLibrary(sites: [tilleuls]).recipientFolders(kind: .cinema).isEmpty)
    }
}
