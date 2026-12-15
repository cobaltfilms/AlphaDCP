import XCTest
import SwiftUI
import AlphaSubDCPRead
@testable import AlphaDCPApp

/// The Quality Control tab and window, every state, in French, at 2×: the
/// navigator at its least width and at 400 pt, and the window at the size it
/// opens at. Nothing is checked: `DCPQCSession.showForRender` only sets what
/// the views show. Gated: set ALPHADCP_QC_REDESIGN_DIR.
@MainActor
final class QCRedesignRenderTests: XCTestCase {

    static let package = URL(fileURLWithPath: "/Volumes/Delivery/AQuietSea_SHR_S-239_EN-EN_BE_51_2K_NUL_20261115_CBT_SMPTE_OV")

    /// A report shaped like a real one: every family, a warning in the
    /// subtitles, a note in the signatures.
    static func report(failing: Bool = false, clean: Bool = false,
                       name: String = package.lastPathComponent) -> DCPValidator.Report {
        typealias Check = DCPValidator.CheckResult
        func passed(_ n: Int, _ category: DCPValidator.Category, _ stem: String,
                    reference: String = "") -> [Check] {
            (1...n).map { Check(name: "\(stem) \($0)", identifier: "check_\(category.rawValue)_\($0)",
                                category: category, reference: reference) }
        }
        var checks: [Check] = []
        checks += passed(16, .package, "Asset map and volume index check", reference: "SMPTE ST 429-9:2014")
        checks += passed(6, .packingList, "Packing list hash check", reference: "SMPTE ST 429-8:2007 6.3")
        checks += passed(23, .composition, "Composition playlist structure check", reference: "SMPTE ST 429-7:2006")
        checks += passed(32, .picture, "Picture essence check", reference: "SMPTE ST 429-4:2006")
        checks += passed(7, .sound, "Sound essence check", reference: "SMPTE ST 429-3:2007")
        checks += passed(25, .timedText, "Subtitle check", reference: "SMPTE ST 428-7:2014")
        if !clean {
            checks.append(Check(name: "First Timed Text Event of Composition Timeline greater than 4s",
                                identifier: "check_subtitle_cpl_first_tt_event", category: .timedText,
                                reference: "SMPTE RDD 52:2020 7.2.4",
                                messages: [.init(level: .warning,
                                                 text: "First Timed Text event of CPL happens earlier than 4 seconds: 00:00:01:22")]))
            checks.append(Check(name: "Signatures", identifier: "check_signature", category: .signature,
                                messages: [.init(level: .note, text: "The package is not signed.")]))
        } else {
            checks += passed(2, .signature, "Signature check")
        }
        checks += passed(3, .naming, "Naming convention check", reference: "ISDCF Naming Convention")
        if failing {
            checks.append(Check(name: "Hash of every asset matches the packing list", identifier: "check_assets_pkl_hash",
                                category: .packingList, reference: "SMPTE ST 429-8:2007 6.3",
                                messages: (1...5).map { reel in
                                    .init(level: .error,
                                          text: "Hash mismatch for j2c_00000000-1111-4222-8333-44444444444\(reel)_reel\(reel).mxf")
                                }))
        }
        var summary = DCPValidator.PackageSummary()
        summary.standard = "SMPTE"
        summary.packageType = "OV"
        return DCPValidator.Report(packageName: name, checks: checks, deepAnalysisRan: true, package: summary)
    }

    static func progress(late: Bool) -> QCProgress {
        var progress = QCProgress()
        progress.deep = true
        progress.states[.keys] = .done
        progress.states[.clairMeta] = late ? .done : .running
        progress.states[.picture] = .running
        if late { progress.states[.fonts] = .done }
        progress.packageBytes = 814_000_000
        progress.module = "check_assets"
        progress.moduleIndex = 6
        progress.moduleCount = 14
        progress.hashed = ["j2c_11111111.mxf": 120_000_000, "j2c_00000000.mxf": 96_000_000]
        progress.hashingFile = "j2c_00000000-1111-4222-8333-444444444444.mxf"
        progress.hashingFileDone = 96_000_000
        progress.hashingFileSize = 180_000_000
        progress.pictureIndex = late ? 3 : 1
        progress.pictureCount = 5
        progress.pictureFrame = 412
        progress.pictureFrames = 913
        return progress
    }

    func testRenderEveryState() throws {
        guard let dir = ProcessInfo.processInfo.environment["ALPHADCP_QC_REDESIGN_DIR"] else {
            throw XCTSkip("set ALPHADCP_QC_REDESIGN_DIR")
        }
        let folder = URL(fileURLWithPath: dir)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        RenderLocalization.begin("fr")
        defer { RenderLocalization.end() }

        let package = Self.package
        let saved = package.deletingLastPathComponent().appendingPathComponent("\(package.lastPathComponent)_QC.html")
        let longName = "AQuietSea-ExtendedDirectorsCut-RestoredVersion_FTR-2_F-239_EN-FR-NL_BE-12_71-ATMOS_4K_ST_20261115_CBT_SMPTE-3D_OV"
        let longPackage = package.deletingLastPathComponent().appendingPathComponent(longName)
        var estimate = QCTimeEstimate()
        estimate.update(elapsed: 10, fraction: 0.2, bytes: 100_000_000)
        estimate.update(elapsed: 14, fraction: 0.27, bytes: 216_000_000)

        let session = DCPQCSession()
        let model = AlphaDCPModel()
        let states: [(String, () -> Void)] = [
            ("1-idle", { session.showForRender(phase: .idle, packageURL: nil) }),
            ("2-running", { session.showForRender(phase: .running, packageURL: package,
                                                  progress: Self.progress(late: false), estimate: estimate,
                                                  startedAt: Date().addingTimeInterval(-74)) }),
            ("3-running-later", { session.showForRender(phase: .running, packageURL: package,
                                                        progress: Self.progress(late: true), estimate: estimate,
                                                        startedAt: Date().addingTimeInterval(-131)) }),
            ("4-clean", { session.showForRender(phase: .finished, packageURL: package,
                                                report: Self.report(clean: true), savedReportURL: saved) }),
            ("5-warnings", { session.showForRender(phase: .finished, packageURL: package,
                                                   report: Self.report(), savedReportURL: saved) }),
            ("6-errors", { session.showForRender(phase: .finished, packageURL: package,
                                                 report: Self.report(failing: true), savedReportURL: saved) }),
            ("7-not-saved", { session.showForRender(phase: .finished, packageURL: package,
                                                    report: Self.report(),
                                                    saveError: "Permission denied") }),
            ("8-long-name", { session.showForRender(phase: .finished, packageURL: longPackage,
                                                    report: Self.report(name: longName),
                                                    savedReportURL: longPackage.deletingLastPathComponent()
                                                        .appendingPathComponent("\(longName)_QC.html")) }),
        ]
        let sizes: [(String, CGSize, Bool)] = [
            ("tab-220", CGSize(width: LayoutExtent.navigatorWidth.minimum, height: 900), false),
            ("tab-400", CGSize(width: 400, height: 900), false),
            ("window", CGSize(width: 640, height: 460), true),
        ]
        for (name, set) in states {
            set()
            for (sizeName, size, isWindow) in sizes {
                let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless],
                                      backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.colorSpace = .sRGB
                window.appearance = NSAppearance(named: .darkAqua)
                let hosting = NSHostingView(rootView: QCWindowView(session: session, model: model, isWindow: isWindow)
                    .environment(\.locale, Locale(identifier: "fr"))
                    .frame(width: size.width, height: size.height))
                hosting.frame = NSRect(origin: .zero, size: size)
                window.contentView = hosting
                RunLoop.main.run(until: Date().addingTimeInterval(0.3))
                hosting.layoutSubtreeIfNeeded()
                try MainWindowRenderTests.writePNG(hosting, size: size,
                                                   to: folder.appendingPathComponent("qc-\(name)-\(sizeName).png").path)
                window.contentView = nil
            }
        }
    }
}
