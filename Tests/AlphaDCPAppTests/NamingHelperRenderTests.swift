import XCTest
import SwiftUI
import AppKit
import AlphaSubDCPRead
@testable import AlphaDCPApp
@testable import AlphaDCPKit

/// Renders the naming helper and the Package row to PNGs, at several widths,
/// when ALPHADCP_RENDER_NAMING names a folder to write them into. Hosted in a
/// real window rather than through ImageRenderer, which draws Forms as
/// blanks.
@MainActor
final class NamingHelperRenderTests: XCTestCase {

    private func render<V: View>(_ view: V, _ size: CGSize, to folder: String, as name: String) throws {
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height)
            .background(Color(nsColor: .windowBackgroundColor)))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        window.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            .write(to: URL(fileURLWithPath: folder).appendingPathComponent("\(name).png"))
        window.close()
    }

    func testRenderTheNamingHelperAndThePackageRow() async throws {
        guard let folder = ProcessInfo.processInfo.environment["ALPHADCP_RENDER_NAMING"] else {
            throw XCTSkip("set ALPHADCP_RENDER_NAMING to a folder")
        }
        let model = AlphaDCPModel()
        model.createProject(title: "A Quiet Sea", profile: .smpteBv21, fps: 25)
        model.document!.dcpCompositions = [
            DCPComposition(standard: .smpte,
                           title: "AQuietSea_FTR-1-AltCut_S-239_EN-fr-CCAP_BE-12_51_4K_ALS_20261201_FAC_SMPTE_OV"),
        ]
        model.prepareNamingForExport()
        let project = model.store!.project

        for width in [220.0, 320.0, 640.0] {
            try render(List { PackageNameRow(model: model, naming: model.naming, project: project) },
                       CGSize(width: width, height: 90), to: folder, as: "package-row-\(Int(width))")
        }
        // A long name of the package's own: both ends shown, cut in the middle.
        model.setPackageName("AQuietSea_FTR-1-AltCut_S-239_EN-fr-CCAP_BE-12_51_4K_ALS_20261201_FAC_SMPTE_OV_PackageEnd")
        for width in [220.0, 520.0] {
            try render(List { PackageNameRow(model: model, naming: model.naming, project: model.store!.project) },
                       CGSize(width: width, height: 90), to: folder, as: "package-row-explicit-\(Int(width))")
        }
        model.naming.seed(from: project.compositions[0].title)
        let work = FileManager.default.temporaryDirectory
            .appendingPathComponent("NamingHelperRender-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let suite = "NamingHelperRender-\(UUID().uuidString)"
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let presets = NamingPresetsModel(defaults: UserDefaults(suiteName: suite)!, defaultFolder: work)
        await presets.reload()
        await presets.save([NamingPreset(code: "FAC", description: "Example Mastering Lab"),
                            NamingPreset(code: "OTH", description: "Other Lab")], to: .facility)
        for (width, height) in [(1040.0, 760.0), (760.0, 860.0), (560.0, 1200.0), (560.0, 520.0)] {
            try render(ISDCFNamingSheet(naming: model.naming, presets: presets, standard: .smpte,
                                        fallbackTitle: "AQuietSea", allowsVersionFile: true,
                                        purpose: .composition(title: project.compositions[0].title)),
                       CGSize(width: width, height: height), to: folder, as: "helper-\(Int(width))x\(Int(height))")
        }
        // Empty fields: placeholders beside values.
        model.naming.rating = ""; model.naming.customModifiers = ""; model.naming.title = ""
        try render(ISDCFNamingSheet(naming: model.naming, presets: presets, standard: .smpte,
                                    fallbackTitle: "AQuietSea", allowsVersionFile: true,
                                    purpose: .package),
                   CGSize(width: 860, height: 900), to: folder, as: "helper-empty")
        // Opened on an existing title: only the facility changed, through a
        // preset over a Facility the CPL already states; a long modifier.
        let title = "Film_FTR-Temp-3D-AnExceptionallyLongDirectorsExtendedModifier_F_EN-fr_INT_51-Atmos_2K_ABC_20240102_XYZ_SMPTE_OV"
        let naming = ISDCFNameModel()
        naming.seed(from: title, compositionRate: 24)
        naming.frameRate = 24
        let opened = naming.fields
        // The Metadata tab holds version 3 and BE; the title says 1 and INT.
        var facts = ExportNameFacts()
        facts.subtitleLanguage = "XX"
        facts.packageType = "OV"
        facts.versionNumber = 3
        facts.territory = "BE"
        naming.facility = "FAC"
        var stored = DCPCPLMetadata()
        stored.facility = "Typed Facility"
        try render(ISDCFNamingSheet(naming: naming, presets: presets, standard: .smpte,
                                    fallbackTitle: title, allowsVersionFile: true,
                                    purpose: .composition(title: title), original: title,
                                    openedFields: opened, nameFacts: facts, storedMetadata: stored),
                   CGSize(width: 760, height: 900), to: folder, as: "helper-edited")
        // A change with no place in the title: Use waits for Rebuild Name.
        let undated = "Film_FTR_F_EN-XX_INT_51_2K_SMPTE_OV"
        naming.seed(from: undated, compositionRate: 24)
        let openedUndated = naming.fields
        naming.studio = "STU"
        try render(ISDCFNamingSheet(naming: naming, presets: presets, standard: .smpte,
                                    fallbackTitle: undated, allowsVersionFile: true,
                                    purpose: .composition(title: undated), original: undated,
                                    openedFields: openedUndated),
                   CGSize(width: 760, height: 900), to: folder, as: "helper-cannot-edit")
        try render(NamingPresetManageSheet(model: presets, list: .facility),
                   CGSize(width: 520, height: 420), to: folder, as: "presets-manage")
        try render(NamingPresetSaveSheet(model: presets, list: .facility, code: "FAC"),
                   CGSize(width: 440, height: 260), to: folder, as: "presets-save")
    }
}
