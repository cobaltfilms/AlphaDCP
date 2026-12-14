import XCTest
import SwiftUI
@testable import AlphaDCPApp

/// Renders the welcome page to a PNG for a look without launching the app,
/// when ALPHADCP_RENDER_WELCOME names the file to write.
@MainActor
final class WelcomeRenderTests: XCTestCase {
    func testRenderTheWelcomePage() throws {
        guard let path = ProcessInfo.processInfo.environment["ALPHADCP_RENDER_WELCOME"] else {
            throw XCTSkip("set ALPHADCP_RENDER_WELCOME to a .png path")
        }
        // The real icon and version: outside the app, NSApp is the test runner.
        let resources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources")
        let icns = try FileManager.default.contentsOfDirectory(atPath: resources.path).first { $0.hasSuffix(".icns") }
        let icon = icns.flatMap { NSImage(contentsOf: resources.appendingPathComponent($0)) }
        let renderer = ImageRenderer(content: WelcomeView(model: AlphaDCPModel(), icon: icon, version: "1.2.1")
            .frame(width: 1280, height: 800))
        renderer.scale = 2
        let image = try XCTUnwrap(renderer.nsImage)
        let bitmap = try XCTUnwrap(image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: path))
    }

    /// The Home window, with the projects in ALPHADCP_RENDER_HOME_RECENTS (a
    /// folder of .alphadcp files) as its recent list.
    func testRenderTheHomeWindow() throws {
        guard let path = ProcessInfo.processInfo.environment["ALPHADCP_RENDER_HOME"] else {
            throw XCTSkip("set ALPHADCP_RENDER_HOME to a .png path")
        }
        let resources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources")
        let icns = try FileManager.default.contentsOfDirectory(atPath: resources.path).first { $0.hasSuffix(".icns") }
        let icon = icns.flatMap { NSImage(contentsOf: resources.appendingPathComponent($0)) }
        let suite = "WelcomeRender-\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let recents = RecentProjects(defaults: UserDefaults(suiteName: suite)!)
        if let folder = ProcessInfo.processInfo.environment["ALPHADCP_RENDER_HOME_RECENTS"] {
            let names = try FileManager.default.contentsOfDirectory(atPath: folder).filter { $0.hasSuffix(".alphadcp") }.sorted()
            for (i, name) in names.enumerated() {
                recents.note(URL(fileURLWithPath: folder).appendingPathComponent(name),
                             at: Date().addingTimeInterval(-Double(names.count - i) * 86_400 * 3))
            }
        }
        let renderer = ImageRenderer(content: HomeView(model: AlphaDCPModel(), recents: recents, icon: icon, version: "1.2.1"))
        renderer.scale = 2
        let image = try XCTUnwrap(renderer.nsImage)
        let bitmap = try XCTUnwrap(image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: path))
    }

    /// Every candidate theme side by side, when ALPHADCP_RENDER_THEMES names
    /// the .png to write — the sheet the colour choice was made from.
    func testRenderTheHomeThemes() throws {
        guard let path = ProcessInfo.processInfo.environment["ALPHADCP_RENDER_THEMES"] else {
            throw XCTSkip("set ALPHADCP_RENDER_THEMES to a .png path")
        }
        let resources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources")
        let icns = try FileManager.default.contentsOfDirectory(atPath: resources.path).first { $0.hasSuffix(".icns") }
        let icon = icns.flatMap { NSImage(contentsOf: resources.appendingPathComponent($0)) }
        let suite = "WelcomeRenderThemes-\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let recents = RecentProjects(defaults: UserDefaults(suiteName: suite)!)
        if let folder = ProcessInfo.processInfo.environment["ALPHADCP_RENDER_HOME_RECENTS"] {
            let names = try FileManager.default.contentsOfDirectory(atPath: folder).filter { $0.hasSuffix(".alphadcp") }.sorted()
            for (i, name) in names.enumerated() {
                recents.note(URL(fileURLWithPath: folder).appendingPathComponent(name),
                             at: Date().addingTimeInterval(-Double(names.count - i) * 86_400 * 3))
            }
        }
        let model = AlphaDCPModel()
        let themes = HomeTheme.all
        let sheet = VStack(alignment: .leading, spacing: 22) {
            ForEach(0..<((themes.count + 1) / 2), id: \.self) { row in
                HStack(alignment: .top, spacing: 22) {
                    ForEach(0..<2, id: \.self) { column in
                        let index = row * 2 + column
                        if index < themes.count {
                            VStack(alignment: .leading, spacing: 10) {
                                Text(verbatim: "\(index + 1) · \(themes[index].name)")
                                    .font(.system(size: 22, weight: .semibold))
                                    .foregroundStyle(.white)
                                HomeView(model: model, recents: recents, icon: icon, version: "1.2.1")
                                    .environment(\.homeTheme, themes[index])
                            }
                        }
                    }
                }
            }
        }
        .padding(28)
        .background(Color(white: 0.14))
        let renderer = ImageRenderer(content: sheet)
        renderer.scale = 1
        let image = try XCTUnwrap(renderer.nsImage)
        let bitmap = try XCTUnwrap(image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: path))
    }
}
