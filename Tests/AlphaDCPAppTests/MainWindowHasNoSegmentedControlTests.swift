import XCTest

/// The main window draws its own segmented keys (`ConsoleKeyGroup`), never
/// `Picker(...).pickerStyle(.segmented)`.
///
/// A system segmented control that SwiftUI re-sets while a file dialog is
/// starting up froze the app for good: AppKit asks the dialog for the
/// accessibility focus, pumps the display loop while it waits, SwiftUI is
/// re-entered mid-update and spins on a dependency cycle. Importing one
/// thing and choosing + ▸ Import… again within three seconds did it, in 1.5.2
/// too (2026-11-23; three hangs in three tries, none in the same sequence
/// once the timeline's two pickers were console keys).
///
/// It cannot be reproduced in a unit test — it needs a real open panel — so
/// this keeps the cause from coming back unnoticed. Sheets and their own
/// windows are not covered: no file dialog opens over them from a menu.
final class MainWindowHasNoSegmentedControlTests: XCTestCase {

    /// The files whose views are on screen in the main window while a file
    /// dialog can be opened from it.
    private static let mainWindowSources = [
        "AlphaDCPContentView.swift", "ReelTimelineView.swift", "BinView.swift", "PlayerArea.swift",
        "PaneTabBar.swift", "MiniTimeline.swift", "SubtitleInspector.swift", "AssetInspector.swift",
        "CPLMetadataEditor.swift", "FindingsPanel.swift", "Panels/DCPReelEditorSheet.swift",
    ]

    func testNoSystemSegmentedPickerInTheMainWindow() throws {
        let app = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // AlphaDCPAppTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // package root
            .appendingPathComponent("Sources/AlphaDCP/App")
        for name in Self.mainWindowSources {
            let url = app.appendingPathComponent(name)
            let source = try String(contentsOf: url, encoding: .utf8)
            let code = source.split(separator: "\n", omittingEmptySubsequences: false)
                .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
                .joined(separator: "\n")
            XCTAssertFalse(code.contains(".pickerStyle(.segmented)"),
                           "\(name) uses a system segmented control in the main window — see ConsoleKeyStyle")
        }
    }
}
