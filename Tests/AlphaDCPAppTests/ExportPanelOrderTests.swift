import XCTest
import SwiftUI
import AppKit
import AlphaDCPKit
@testable import AlphaDCPApp

/// Every option of the export window comes before its Export button (GitHub
/// issue cobaltfilms/AlphaDCP#40). The form is drawn from
/// `ExportPanelSection.allCases`, so this order is the order on screen.
@MainActor
final class ExportPanelOrderTests: XCTestCase {

    func testEveryOptionComesBeforeTheExportButton() throws {
        let order = ExportPanelSection.allCases
        let export = try XCTUnwrap(order.firstIndex(of: .export))
        for (index, section) in order.enumerated() where section.decidesTheExport {
            XCTAssertLessThan(index, export, "\(section) holds an option, so it goes above Export")
        }
        for section in order[(export + 1)...] {
            XCTAssertFalse(section.decidesTheExport, "\(section) is under the button")
        }
    }

    /// The QC after the export, and encryption, are what the button is about
    /// to do: they are the sections right above it.
    func testQCAfterExportAndEncryptionSitJustAboveTheButton() throws {
        let order = ExportPanelSection.allCases
        let export = try XCTUnwrap(order.firstIndex(of: .export))
        XCTAssertEqual(order[export - 1], .afterExport)
        XCTAssertEqual(order[export - 2], .signingAndEncryption)
    }

    /// The reordered form still builds and lays out, with and without an
    /// encrypted project.
    func testTheExportWindowRendersInBothStates() throws {
        for encrypt in [false, true] {
            let model = AlphaDCPModel()
            model.createProject(title: "Order", profile: .smpte422, fps: 24)
            model.store?.updatePackaging { $0.encrypt = encrypt }
            let document = try XCTUnwrap(model.document)
            let size = CGSize(width: 900, height: 1600)
            let host = NSHostingView(rootView: ExportWindow(document: document)
                .frame(width: size.width, height: size.height))
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.4))
            XCTAssertFalse(host.subviews.isEmpty)
            XCTAssertFalse(model.isDirty, "opening the Export window is not an edit")
            window.close()
        }
    }
}
