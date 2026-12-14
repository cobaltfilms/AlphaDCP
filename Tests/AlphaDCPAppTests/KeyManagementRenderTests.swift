import XCTest
import SwiftUI
import AppKit
@testable import AlphaDCPApp
@testable import AlphaDCPKit

/// Renders each Key Management tab to a PNG, from a throwaway address book,
/// when ALPHADCP_RENDER_KEYS names a folder to write them into. Hosted in a
/// real window rather than through ImageRenderer, which draws Forms and
/// Tables as blanks.
@MainActor
final class KeyManagementRenderTests: XCTestCase {

    func testRenderTheKeyManagementTabs() async throws {
        guard let folder = ProcessInfo.processInfo.environment["ALPHADCP_RENDER_KEYS"] else {
            throw XCTSkip("set ALPHADCP_RENDER_KEYS to a folder")
        }
        let work = FileManager.default.temporaryDirectory
            .appendingPathComponent("KeyManagementRender-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: work) }
        let store = KeyLibraryStore(root: work.appendingPathComponent("Library", isDirectory: true),
                                    station: "Station A")
        let day: TimeInterval = 86_400
        func device(_ name: String, _ cn: String, days: Double) -> KeyDevice {
            KeyDevice(name: name, certificateFile: "x.pem", originalFilename: "\(cn).cert.pem",
                      certificate: CertificateInfo(commonName: cn, organization: "Doremi",
                                                   dnQualifier: "abc=",
                                                   // One per device: the book holds a certificate once.
                                                   thumbprint: Data((cn + "|" + name + String(repeating: " ", count: 20))
                                                    .utf8.prefix(20)).base64EncodedString(),
                                                   notBefore: Date().addingTimeInterval(-400 * day),
                                                   notAfter: Date().addingTimeInterval(days * day)))
        }
        let prisma = KeySite(name: "Prisma", city: "Bruxelles", country: "BE",
                             email: "projection@prisma.example", languageCode: "fr",
                             devices: [device("Salle 1", "SM.DOREMI.IMB-400001", days: 700),
                                       device("Salle 2", "SM.DOREMI.IMB-400002", days: 12),
                                       device("Salle 3", "SM.GDC.SX4000-A2", days: -3)])
        let folio = KeySite(name: "Folio", city: "Riverside", languageCode: "fr",
                             devices: [device("Studio 5", "SM.BARCO.ICMP-2201", days: 900)])
        let lab = KeySite(kind: .facility, name: "Example Lab Paris", email: "kdm@lab.example",
                          languageCode: "fr", devices: [device("Mastering", "CS.EXAMPLELAB.KDM-01", days: 2000)])
        for site in [prisma, folio, lab] { try store.upsert(site) }
        try store.record([
            IssuedKeyRecord(issued: Date().addingTimeInterval(-2 * day), kind: .kdm,
                            contentTitle: "A Quiet Sea", sourceName: "AQuietSea.dcpdig",
                            siteID: prisma.id, deviceID: prisma.devices[0].id,
                            siteName: "Prisma", deviceName: "Salle 1",
                            notBefore: Date().addingTimeInterval(-day), notAfter: Date().addingTimeInterval(6 * day),
                            files: [], emailed: Date()),
            IssuedKeyRecord(issued: Date().addingTimeInterval(-30 * day), kind: .dkdm,
                            contentTitle: "A Quiet Sea", sourceName: "AQuietSea.dcpdig",
                            siteID: lab.id, deviceID: lab.devices[0].id,
                            siteName: "Example Lab Paris", deviceName: "Mastering",
                            notBefore: Date().addingTimeInterval(-30 * day), notAfter: Date().addingTimeInterval(335 * day),
                            files: []),
        ])

        // Folders, a lab, a site whose certificates say it is filed in the
        // wrong category, and a DKDM addressed to another station's signer.
        let belgium = try store.createFolder(name: "Belgium", kind: .cinema)
        let brussels = try store.createFolder(name: "Brussels", kind: .cinema, parentID: belgium.id)
        let distributors = try store.createFolder(name: "Distributors", kind: .facility)
        _ = try store.createFolder(name: "Empty Circuit", kind: .cinema)
        try store.moveSites([prisma.id, folio.id], toFolder: brussels.id, kind: .cinema)
        try store.moveSites([lab.id], toFolder: distributors.id, kind: .facility)
        let misfiled = KeySite(name: "Mastering Suite", city: "Lyon",
                               devices: [device("Clipster", "MDA MDI SM.Clipster.100000001", days: 1500)])
        try store.upsert(misfiled)
        let split = KeySite(name: "Delivery 2026-04", devices: [
            device("20260429_CXB/Salle 1", "SM PR.Barco-ICMP.0000000001", days: 600),
            device("Studio Nord/Screen 2", "SM.Sony.XCT-M10.2200001", days: 600)])
        try store.upsert(split)

        let signerDir = work.appendingPathComponent("Signer", isDirectory: true)
        try FileManager.default.createDirectory(at: signerDir, withIntermediateDirectories: true)
        let openssl = Process()
        openssl.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        openssl.arguments = ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", "leaf.key",
                             "-out", "leaf.pem", "-days", "30", "-subj", "/O=Test Facility/CN=CS.station-a.leaf"]
        openssl.currentDirectoryURL = signerDir
        openssl.standardOutput = FileHandle.nullDevice
        openssl.standardError = FileHandle.nullDevice
        try openssl.run()
        openssl.waitUntilExit()
        for (title, subject) in [("A Quiet Sea", "CN=CS.station-a.leaf"),
                                 ("Northern Lights", "dnQualifier=bm90IG91cnM=,CN=CS.station-b.leaf")] {
            let file = work.appendingPathComponent("\(UUID().uuidString).xml")
            try Data("<DKDM>\(title)</DKDM>".utf8).write(to: file)
            try store.addReceivedDKDM(at: file) { _ in
                .init(contentTitle: title, cplID: UUID(), notBefore: Date().addingTimeInterval(-day),
                      notAfter: Date().addingTimeInterval(60 * day), keyCount: 2, recipientSubject: subject)
            }
        }

        // A sync controller of its own, on its own settings, sharing through a
        // temporary folder: the status line shows a real pass.
        let suite = "KeyManagementRenderTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let sharedFolder = work.appendingPathComponent("Shared", isDirectory: true)
        try FileManager.default.createDirectory(at: sharedFolder, withIntermediateDirectories: true)
        let sync = KeyLibrarySyncController(store: store, defaults: defaults)
        try await sync.shareLibrary(in: sharedFolder)

        // Folders open as an operator would have left them. The setting is
        // put back afterwards.
        let expansionKey = "KeyManagement.expandedFolders"
        let previousExpansion = UserDefaults.standard.string(forKey: expansionKey)
        defer { UserDefaults.standard.set(previousExpansion, forKey: expansionKey) }
        UserDefaults.standard.set(KeySidebarExpansion.encode([belgium.id, brussels.id, distributors.id]),
                                  forKey: expansionKey)

        let importFolder = URL(fileURLWithPath: "/Volumes/Deliveries/CERTS", isDirectory: true)
        func found(_ sub: String?, _ cn: String) -> KeyImportPlanner.Found {
            .init(subfolder: sub, certificate: CertificateInfo(commonName: cn, thumbprint: UUID().uuidString))
        }
        let importPlan = KeyImportPlan(sources: [KeyImportPlanner.plan(folder: importFolder, found: [
            found("20260429_CXB", "SM PR.Barco-ICMP.0000000001"),
            found("20260429_CXB", "LE SPB MD FM SM.DCP2000-240001"),
            found("Studio Nord", "SM.Sony.XCT-M10.2200001"),
            found("Post House", "CS.gridlab.smpte-430-2.LEAF"),
        ])])

        // What Dolby's site answers for one of each case it knows.
        func offer(_ serial: String, _ dir: String, _ file: String, _ product: String,
                   _ flavour: DolbyCertificates.Flavour, later: Bool = false) -> DolbyCertificates.Offer {
            .init(serial: serial, fileName: file,
                  url: URL(string: "https://www.dolbycustomer.com/cinema/Certificates/Download?id=10&dir=/certificates/\(dir)&file=\(file)")!,
                  product: product, flavour: flavour, isLaterVersion: later)
        }
        let dolbyAnswer: [DolbyCertificates.SerialResult] = [
            .init(serial: "234500", offers: [offer("234500", "234xxx", "Dolby-IMB-234500.dcicerts.zip", "IMB", .combined)]),
            .init(serial: "1500", offers: [
                offer("1500", "CAT745_1000_thru_1999", "cert_Dolby-CAT745-1500.zip", "CAT745", .smpte),
                offer("1500", "DSP100_1000_thru_1999", "cert_Dolby256-DSP100-1500.zip", "DSP100", .smpte)]),
            .init(serial: "360100", offers: [
                offer("360100", "360xxx", "cert_Dolby-IMS3000-360100-03-MPEG.zip", "IMS3000", .interop, later: true),
                offer("360100", "360xxx", "cert_Dolby-IMS3000-360100-03-SMPTE.zip", "IMS3000", .smpte, later: true)]),
            .init(serial: "99999999", offers: []),
        ]

        let keys = KeyManagementModel(store: store, signerDirectory: signerDir, sync: sync)
        let model = AlphaDCPModel()
        let page = CGSize(width: 900, height: 760)
        let pages: [(String, AnyView, CGSize)] = [
            ("issue", AnyView(KeyIssueView(model: model, keys: keys)), page),
            // Narrowed to one word, with a screen ticked that the filter hides.
            ("issue-filtered", AnyView(KeyIssueView(model: model, keys: keys,
                                                    initialFilter: KeyRecipientFilter(query: "prisma salle 2"),
                                                    initialSelection: [prisma.devices[1].id, folio.devices[0].id])),
             page),
            ("dolby-sheet", AnyView(DolbyCertificateSheet(
                store: store, siteID: prisma.id, serials: "234500, 1500, 360100, 99999999",
                answer: dolbyAnswer) { _ in }), CGSize(width: 620, height: 520)),
            ("sites", AnyView(KeySitesView(keys: keys)), page),
            ("sites-hint", AnyView(KeySitesView(keys: keys, initialSelection: [misfiled.id])), page),
            ("sites-split", AnyView(KeySitesView(keys: keys, initialSelection: [split.id])), page),
            ("sites-multi", AnyView(KeySitesView(keys: keys, initialSelection: [prisma.id, folio.id])), page),
            ("sites-folder", AnyView(KeySitesView(keys: keys, initialSelection: [brussels.id])), page),
            // Taller than the sheet opens, so every section is in the picture.
            ("library-sheet", AnyView(KeyLibrarySheet(keys: keys, sync: sync)),
             CGSize(width: 620, height: 1260)),
            ("import-sheet", AnyView(KeyImportSheet(plan: importPlan, store: store) { _ in }),
             CGSize(width: 640, height: 480)),
            ("keys", AnyView(KeyLibraryView(keys: keys)), page),
            ("history", AnyView(KeyHistoryView(keys: keys)), page),
        ]
        for (name, view, size) in pages {
            // The window background is drawn into the image: without it the
            // areas outside lists and forms come out transparent, and the
            // dark-mode text on them invisible.
            let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height)
                .background(Color(nsColor: .windowBackgroundColor)))
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.6))
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                .write(to: URL(fileURLWithPath: folder).appendingPathComponent("\(name).png"))
            window.close()
        }
    }
}
