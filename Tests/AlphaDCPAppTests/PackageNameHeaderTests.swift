import XCTest
import SwiftUI
import AlphaSubDCPRead
import AlphaDCPKit
@testable import AlphaDCPApp

/// The Package row (`PackageNameRow`), which names the package's folder, is
/// at the top of the Composition pane — above the CPL tabs and above the list
/// — since the navigator's outline of CPLs that held it is gone.
@MainActor
final class PackageNameHeaderTests: XCTestCase {

    private var savedCentreTab: String?
    private var savedListShown = false

    override func setUp() {
        super.setUp()
        let store = WindowLayoutStore.shared
        savedCentreTab = store.layout.tabs[.centre]
        savedListShown = store.compositionListShown
    }

    override func tearDown() {
        let store = WindowLayoutStore.shared
        store.setTab(.centre, AlphaDCPContentView.CentreTab(rawValue: savedCentreTab ?? "") ?? .timeline,
                     default: AlphaDCPContentView.CentreTab.timeline)
        store.setCompositionListShown(savedListShown)
        super.tearDown()
    }

    /// The text fields of the window, with what each shows when empty.
    private func placeholders(in view: NSView) -> [String] {
        var found: [String] = []
        if let field = view as? NSTextField {
            found.append(field.placeholderString ?? field.placeholderAttributedString?.string ?? "")
        }
        for sub in view.subviews { found += placeholders(in: sub) }
        return found
    }

    private func renderedPlaceholders(_ model: AlphaDCPModel, list: Bool) -> [String] {
        let store = WindowLayoutStore.shared
        store.setTab(.centre, AlphaDCPContentView.CentreTab.reels, default: AlphaDCPContentView.CentreTab.timeline)
        store.setCompositionListShown(list)
        let size = CGSize(width: 1440, height: 900)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let hosting = NSHostingView(rootView: AlphaDCPContentView(model: model)
            .frame(width: size.width, height: size.height))
        hosting.frame = NSRect(origin: .zero, size: size)
        window.contentView = hosting
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        hosting.layoutSubtreeIfNeeded()
        defer { window.contentView = nil }
        return placeholders(in: hosting)
    }

    private func project(withCPLs count: Int) throws -> AlphaDCPModel {
        let model = AlphaDCPModel()
        model.createProject(title: "Header", profile: .smpteBv21, fps: 24)
        let document = try XCTUnwrap(model.document)
        document.dcpCompositions = (0..<count).map {
            DCPComposition(standard: .smpte, title: "Feature_FTR-\($0 + 1)_F_EN-FR_51_2K_20261201_SMPTE_OV")
        }
        return model
    }

    /// One CPL and several, the CPLs as tabs and as a list: the package's
    /// name field is in the window, with the name the export would write.
    func testTheCompositionPaneHostsThePackageRow() throws {
        for count in [1, 3] {
            for list in [false, true] {
                let model = try project(withCPLs: count)
                let project = try XCTUnwrap(model.store?.project)
                XCTAssertTrue(PackageNameHeader.shows(project))
                let shown = renderedPlaceholders(model, list: list)
                // Read after the row appeared: it prepares the naming helper
                // as the Export window does, which the combined name reads.
                let name = try XCTUnwrap(ExportNaming.packageName(project: project, naming: model.naming,
                                                                  tracks: model.namingTracks)?.name)
                XCTAssertTrue(shown.contains(name),
                              "\(count) CPL(s), \(list ? "list" : "tabs"): the package's name is in the window")
            }
        }
    }

    /// No CPL yet: nothing to name, and no empty band above the
    /// placeholder that makes the first CPL (or the empty list).
    func testWithNoCPLThereIsNoPackageRow() throws {
        let model = try project(withCPLs: 0)
        let project = try XCTUnwrap(model.store?.project)
        XCTAssertFalse(PackageNameHeader.shows(project))
        XCTAssertNil(ExportNaming.packageName(project: project, naming: model.naming,
                                              tracks: model.namingTracks),
                     "the row would show nothing either")
        for list in [false, true] {
            XCTAssertFalse(renderedPlaceholders(model, list: list).contains("Package name"))
        }
    }
}
