import XCTest
import AppKit
import CoreImage
import SwiftUI
import AlphaSubDCPRead
import AlphaSubDCPPlayback
import AlphaSubUI
@testable import AlphaDCPApp

/// Off-screen renders of the main window on a real DCP, and of the Quality
/// Control window, for a person to judge the look. No window is ever ordered
/// in, and nothing is written beside the package. Skipped unless asked for:
///
///     ALPHADCP_MAIN_RENDER_OUT=/path/to/main.png \
///     [ALPHADCP_MAIN_RENDER_APPEARANCE=light|dark] [ALPHADCP_RENDER_DCP=/path/to/DCP] \
///     swift test --filter MainWindowRenderTests/testRenderTheMainWindow
///
///     ALPHADCP_QC_RENDER_DIR=/path/to/folder swift test --filter MainWindowRenderTests/testRenderTheQCWindow
///
/// The picture is composited by the window server (a sample-buffer layer),
/// which an off-screen render cannot capture: the player shows a frame of the
/// same package decoded here instead (`PlayerArea.snapshotStill`).
@MainActor
final class MainWindowRenderTests: XCTestCase {

    /// The "A Quiet Sea" demo package, under ALPHADCP_SAMPLES (demo-dcp/film/).
    static let demoDCP = (ProcessInfo.processInfo.environment["ALPHADCP_SAMPLES"] ?? NSTemporaryDirectory())
        + "/demo-dcp/film/AQuietSea_SHR_S-239_EN-EN_BE_51_2K_NUL_20261115_CBT_SMPTE_OV"

    func testRenderTheMainWindow() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let outPath = env["ALPHADCP_MAIN_RENDER_OUT"] else { throw XCTSkip("set ALPHADCP_MAIN_RENDER_OUT") }
        let package = URL(fileURLWithPath: env["ALPHADCP_RENDER_DCP"] ?? Self.demoDCP)
        guard FileManager.default.fileExists(atPath: package.appendingPathComponent("ASSETMAP.xml").path)
        else { throw XCTSkip("no package at \(package.path)") }

        let model = AlphaDCPModel()
        XCTAssertTrue(model.importDCP(at: package))
        let composition = try XCTUnwrap(model.store?.project.compositions.first)

        // A frame six seconds in (a cue is on screen there), decoded the way
        // the player decodes it.
        let seconds = 6.0
        if let path = composition.reels.first?.picture?.filePath {
            let url = path.hasPrefix("/") ? URL(fileURLWithPath: path) : package.appendingPathComponent(path)
            let source = try DCPFrameSource(pictureURL: url, editRate: composition.editRate)
            let frame = try await source.frame(at: Int(seconds * composition.editRate))
            let image = CIImage(cvPixelBuffer: frame.pixelBuffer)
            PlayerArea.snapshotStill = CIContext().createCGImage(image, from: image.extent)
        }
        defer { PlayerArea.snapshotStill = nil }

        // ALPHADCP_MAIN_RENDER_GUIDES=1: a dark grey viewer background and the
        // subtitle line guides on, to see both still reach the picture.
        let guides = ViewerGuideSettings.shared
        let (background, safeArea) = (guides.background, guides.showsSubtitleSafeArea)
        if env["ALPHADCP_MAIN_RENDER_GUIDES"] == "1" {
            guides.background = .darkGrey
            guides.showsSubtitleSafeArea = true
        }
        defer { guides.background = background; guides.showsSubtitleSafeArea = safeArea }

        // ALPHADCP_MAIN_RENDER_FOLDED=1: the three panes folded to their rails.
        let foldKeys = [PaneFoldKey.navigator, PaneFoldKey.centre, PaneFoldKey.inspector]
        let folded = env["ALPHADCP_MAIN_RENDER_FOLDED"] == "1"
        for key in foldKeys { UserDefaults.standard.set(folded, forKey: key) }
        defer { for key in foldKeys { UserDefaults.standard.removeObject(forKey: key) } }

        let size = CGSize(width: 1440, height: 900)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.colorSpace = .sRGB
        switch env["ALPHADCP_MAIN_RENDER_APPEARANCE"] {
        case "light": window.appearance = NSAppearance(named: .aqua)
        case "dark": window.appearance = NSAppearance(named: .darkAqua)
        default: break
        }
        let hosting = NSHostingView(rootView: AlphaDCPContentView(model: model)
            .frame(width: size.width, height: size.height))
        hosting.frame = NSRect(origin: .zero, size: size)
        window.contentView = hosting

        // The picture and the sound open on the main run loop.
        model.startDCPPlayback(composition: composition)
        let deadline = Date().addingTimeInterval(120)
        while Date() < deadline {
            try await Task.sleep(for: .milliseconds(100))
            if model.playbackEngine.isVideoLoaded, model.dcpPicture != nil { break }
        }
        model.playbackEngine.seek(to: seconds)
        // The timeline's waveforms analyse in the background.
        for _ in 0..<80 { try await Task.sleep(for: .milliseconds(100)) }
        hosting.layoutSubtreeIfNeeded()

        try write(hosting, size: size, to: outPath)
        model.stopDCPPlayback()
        window.contentView = nil
    }

    /// The Quality Control window: waiting for a package, running (made-up
    /// progress) and finished (a made-up report), dark and light. Nothing is
    /// checked: `DCPQCSession.showForRender` only sets what the views show.
    func testRenderTheQCWindow() throws {
        guard let dir = ProcessInfo.processInfo.environment["ALPHADCP_QC_RENDER_DIR"] else {
            throw XCTSkip("set ALPHADCP_QC_RENDER_DIR")
        }
        let folder = URL(fileURLWithPath: dir)
        let package = URL(fileURLWithPath: "/Volumes/Delivery/AQuietSea_SHR_S-239_EN-EN_BE_51_2K_NUL_20261115_CBT_SMPTE_OV")

        var progress = QCProgress()
        progress.deep = true
        progress.states[.keys] = .done
        progress.states[.clairMeta] = .running
        progress.states[.picture] = .running
        progress.packageBytes = 814_000_000
        progress.module = "check_assets"
        progress.moduleIndex = 6
        progress.moduleCount = 14
        progress.hashed = ["j2c_11111111.mxf": 120_000_000, "j2c_00000000.mxf": 96_000_000]
        progress.hashingFile = "j2c_00000000-1111-4222-8333-444444444444.mxf"
        progress.hashingFileDone = 96_000_000
        progress.hashingFileSize = 180_000_000
        progress.pictureIndex = 1
        progress.pictureCount = 5
        progress.pictureFrame = 412
        progress.pictureFrames = 913
        var estimate = QCTimeEstimate()
        estimate.update(elapsed: 10, fraction: 0.2, bytes: 100_000_000)
        estimate.update(elapsed: 14, fraction: 0.27, bytes: 216_000_000)

        var report = DCPValidator.Report(packageName: package.lastPathComponent, deepAnalysisRan: true)
        report.checks = [
            .init(name: "Subtitle fonts cover every character", identifier: "ST428-7-FONT-COVERAGE",
                  source: .clairMeta),
            .init(name: "Picture frames decode", identifier: "check_picture_frames", source: .clairMeta),
            .init(name: "The PKL AnnotationText matches the CPL", identifier: "check_pkl_annotation_text",
                  messages: [.init(level: .warning,
                                   text: "AnnotationText differs from the CPL ContentTitleText")]),
            .init(name: "Signatures", identifier: "check_signature",
                  messages: [.init(level: .note, text: "The package is not signed.")]),
        ]

        let session = DCPQCSession()
        let model = AlphaDCPModel()
        let states: [(String, () -> Void)] = [
            ("idle", { session.showForRender(phase: .idle, packageURL: nil) }),
            ("running", { session.showForRender(phase: .running, packageURL: package, progress: progress,
                                                estimate: estimate, startedAt: Date().addingTimeInterval(-74)) }),
            // A track file whose name is longer than the line: one line,
            // truncated in the middle, as before the narrow layouts.
            ("running-long", {
                var long = progress
                long.hashingFile = "j2c_00000000-1111-4222-8333-444444444444_a_much_longer_track_file_name_for_the_render.mxf"
                session.showForRender(phase: .running, packageURL: package, progress: long,
                                      estimate: estimate, startedAt: Date().addingTimeInterval(-74))
            }),
            ("finished", { session.showForRender(phase: .finished, packageURL: package, report: report,
                                                 savedReportURL: package.deletingLastPathComponent()
                                                     .appendingPathComponent("\(package.lastPathComponent)_QC.html")) }),
        ]
        let size = CGSize(width: 640, height: 460)
        for appearance in ["dark", "light"] {
            for (name, set) in states {
                set()
                let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless],
                                      backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.colorSpace = .sRGB
                window.appearance = NSAppearance(named: appearance == "light" ? .aqua : .darkAqua)
                let hosting = NSHostingView(rootView: QCWindowView(session: session, model: model)
                    .frame(width: size.width, height: size.height))
                hosting.frame = NSRect(origin: .zero, size: size)
                window.contentView = hosting
                RunLoop.main.run(until: Date().addingTimeInterval(0.3))
                hosting.layoutSubtreeIfNeeded()
                try write(hosting, size: size,
                          to: folder.appendingPathComponent("qc-\(name)-\(appearance).png").path)
                window.contentView = nil
            }
        }
        // The navigator's Quality Control tab, at the navigator's least
        // width: rows wrap or truncate, nothing runs off the right edge.
        let narrow = CGSize(width: LayoutExtent.navigatorWidth.minimum, height: 720)
        for (name, set) in states {
            set()
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: narrow), styleMask: [.borderless],
                                  backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.colorSpace = .sRGB
            window.appearance = NSAppearance(named: .darkAqua)
            let hosting = NSHostingView(rootView: QCWindowView(session: session, model: model, isWindow: false)
                .frame(width: narrow.width, height: narrow.height))
            hosting.frame = NSRect(origin: .zero, size: narrow)
            window.contentView = hosting
            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
            hosting.layoutSubtreeIfNeeded()
            try write(hosting, size: narrow, to: folder.appendingPathComponent("qc-navigator-\(name).png").path)
            window.contentView = nil
        }
    }

    /// The Composition pane's list of CPLs: the tabs' labels and the whole
    /// names in a column, the current CPL marked, at the timeline pane's
    /// least height and a narrow centre column.
    func testRenderTheCompositionList() throws {
        guard let dir = ProcessInfo.processInfo.environment["ALPHADCP_PANES_RENDER_DIR"] else {
            throw XCTSkip("set ALPHADCP_PANES_RENDER_DIR")
        }
        let model = AlphaDCPModel()
        model.createProject(title: "Render", profile: .smpteBv21, fps: 24)
        let document = try XCTUnwrap(model.document)
        document.dcpCompositions = [
            "Feature_FTR-1_F_EN-FR_FR-15_51_2K_ST_20261201_FAC_SMPTE_OV",
            "Feature_FTR-1_F_EN-NL_BE-12_51_2K_ST_20261201_FAC_SMPTE_VF",
            "Feature_FTR-1_F_EN-XX_US-PG13_71-ATMOS_2K_ST_20261201_FAC_SMPTE_VF",
            "",
        ].map { DCPComposition(standard: .smpte, title: $0) }
        let current = document.dcpCompositions[1].uuid
        for (name, size) in [("wide", CGSize(width: 900, height: 200)), ("narrow", CGSize(width: 420, height: 200))] {
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless],
                                  backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.colorSpace = .sRGB
            window.appearance = NSAppearance(named: .darkAqua)
            let hosting = NSHostingView(rootView: CPLListPane(document: document, model: model,
                                                              selectedCompositionID: current)
                .consoleAccent(.dcp)
                .background(Theme.panel)
                .frame(width: size.width, height: size.height))
            hosting.frame = NSRect(origin: .zero, size: size)
            window.contentView = hosting
            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
            hosting.layoutSubtreeIfNeeded()
            try write(hosting, size: size,
                      to: URL(fileURLWithPath: dir).appendingPathComponent("cpl-list-\(name).png").path)
            window.contentView = nil
        }
    }

    /// The Package row at the top of the Composition pane, with one CPL and
    /// with several, at the centre column's least width and a wide one.
    func testRenderThePackageHeader() throws {
        guard let dir = ProcessInfo.processInfo.environment["ALPHADCP_PANES_RENDER_DIR"] else {
            throw XCTSkip("set ALPHADCP_PANES_RENDER_DIR")
        }
        for count in [1, 3] {
            let model = AlphaDCPModel()
            model.createProject(title: "Render", profile: .smpteBv21, fps: 24)
            let document = try XCTUnwrap(model.document)
            document.dcpCompositions = (0..<count).map {
                DCPComposition(standard: .smpte,
                               title: "Feature_FTR-\($0 + 1)_F_EN-FR_FR-15_51_2K_ST_20261201_FAC_SMPTE_OV")
            }
            for width in [AlphaDCPContentView.centreMinimumWidth, 900] {
                let size = CGSize(width: width, height: 90)
                let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless],
                                      backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.colorSpace = .sRGB
                window.appearance = NSAppearance(named: .darkAqua)
                let project = try XCTUnwrap(model.store?.project)
                let hosting = NSHostingView(rootView: VStack(spacing: 0) {
                    PackageNameHeader(model: model, naming: model.naming, project: project)
                    Spacer(minLength: 0)
                }
                .consoleAccent(.dcp)
                .background(Theme.panel)
                .frame(width: size.width, height: size.height))
                hosting.frame = NSRect(origin: .zero, size: size)
                window.contentView = hosting
                RunLoop.main.run(until: Date().addingTimeInterval(0.3))
                hosting.layoutSubtreeIfNeeded()
                try write(hosting, size: size, to: URL(fileURLWithPath: dir)
                    .appendingPathComponent("package-header-\(count)-\(Int(width)).png").path)
                window.contentView = nil
            }
        }
    }

    private func write(_ view: NSView, size: CGSize, to path: String) throws {
        try Self.writePNG(view, size: size, to: path)
    }

    /// `view` as a PNG at 2×.
    static func writePNG(_ view: NSView, size: CGSize, to path: String) throws {
        let scale: CGFloat = 2
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale),
                                                 pixelsHigh: Int(size.height * scale), bitsPerSample: 8,
                                                 samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                 colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        rep.size = size
        view.cacheDisplay(in: view.bounds, to: rep)
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: path))
    }
}
