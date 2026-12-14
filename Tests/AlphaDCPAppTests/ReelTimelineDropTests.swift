import XCTest
import AppKit
@testable import AlphaDCPApp
import AlphaSubDCPRead

/// A Bin asset dropped on the reel timeline. The drag is simulated, but the
/// pasteboard is the one the Bin's `PoolAssetDrag.provider` writes and the
/// path through `performDragOperation` is the real one.
@MainActor
final class ReelTimelineDropTests: XCTestCase {

    private final class FakeDrag: NSObject, NSDraggingInfo {
        let pasteboard: NSPasteboard
        let location: NSPoint
        weak var window: NSWindow?
        init(pasteboard: NSPasteboard, location: NSPoint, window: NSWindow?) {
            self.pasteboard = pasteboard; self.location = location; self.window = window
        }
        var draggingDestinationWindow: NSWindow? { window }
        var draggingSourceOperationMask: NSDragOperation { [.copy, .generic, .move] }
        var draggingLocation: NSPoint { location }
        var draggedImageLocation: NSPoint { location }
        var draggedImage: NSImage? { nil }
        var draggingPasteboard: NSPasteboard { pasteboard }
        var draggingSource: Any? { nil }
        var draggingSequenceNumber: Int { 1 }
        func slideDraggedImage(to screenPoint: NSPoint) {}
        var draggingFormation: NSDraggingFormation = .default
        var animatesToDestination: Bool = false
        var numberOfValidItemsForDrop: Int = 1
        func enumerateDraggingItems(options enumOpts: NSDraggingItemEnumerationOptions = [],
                                    for view: NSView?, classes classArray: [AnyClass],
                                    searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:],
                                    using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
        var springLoadingHighlight: NSSpringLoadingHighlight { .none }
        func resetSpringLoading() {}
    }

    private func pasteboard(carrying id: UUID) -> NSPasteboard {
        let board = NSPasteboard(name: NSPasteboard.Name("ReelTimelineDropTests-\(UUID())"))
        board.clearContents()
        let data = Data(id.uuidString.utf8)
        board.declareTypes([NSPasteboard.PasteboardType(PoolAssetDrag.identifier), .string], owner: nil)
        board.setData(data, forType: NSPasteboard.PasteboardType(PoolAssetDrag.identifier))
        board.setData(data, forType: .string)
        return board
    }

    /// Drops `kind` at (400, y) and reports the reel it landed on, or nil.
    private func drop(_ kind: DCPAssetKind, at y: CGFloat, on composition: DCPComposition) -> Int? {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let view = ReelTimelineNSView(frame: NSRect(x: 0, y: 0, width: 900, height: 400))
        window.contentView = view
        view.composition = composition
        view.assetKindForID = { _ in kind }
        var landed: Int?
        view.onDropAsset = { _, reel in landed = reel }
        let drag = FakeDrag(pasteboard: pasteboard(carrying: UUID()),
                            location: NSPoint(x: 400, y: y), window: window)
        guard view.draggingEntered(drag) == .copy, view.performDragOperation(drag) else { return nil }
        return landed
    }

    /// Anywhere on an empty composition: its lanes are not drawn, so there is
    /// nothing to aim at, and every point has to take the first asset.
    func testAnEmptyCompositionTakesADropAnywhere() {
        let composition = DCPComposition(uuid: UUID(), standard: .smpte, title: "CPL", reels: [])
        for kind in [DCPAssetKind.picture, .sound, .subtitle] {
            for y in stride(from: 5, to: 400, by: 15) {
                XCTAssertEqual(drop(kind, at: CGFloat(y), on: composition), 0,
                               "\(kind) refused at y \(y)")
            }
        }
    }

    /// The report (2026-11-23): the same drag worked or not by a few points,
    /// because only the essence lanes took a drop. Over the ruler, the REELS
    /// bar or the MARKERS lane it was refused without a word.
    func testEveryBandOfAReelTakesTheDrop() {
        let picture = DCPAssetRef(kind: .picture, editRateNum: 24, intrinsicDuration: 240, duration: 240)
        let composition = DCPComposition(uuid: UUID(), standard: .smpte, title: "CPL",
                                         reels: [DCPReel(picture: picture)])
        for kind in [DCPAssetKind.picture, .sound, .subtitle] {
            for y in stride(from: 5, to: 400, by: 15) {
                XCTAssertEqual(drop(kind, at: CGFloat(y), on: composition), 0,
                               "\(kind) refused at y \(y)")
            }
        }
    }

    func testTheReelIsWhereAlongTheTimeAxis() {
        let ranges: [(start: Double, end: Double)] = [(0, 10), (10, 25)]
        XCTAssertEqual(ReelTimelineNSView.dropReelIndex(atTime: 3, reelRanges: ranges, reelCount: 2), 0)
        XCTAssertEqual(ReelTimelineNSView.dropReelIndex(atTime: 12, reelRanges: ranges, reelCount: 2), 1)
        XCTAssertEqual(ReelTimelineNSView.dropReelIndex(atTime: 30, reelRanges: ranges, reelCount: 2), 2,
                       "past the last reel appends")
        XCTAssertEqual(ReelTimelineNSView.dropReelIndex(atTime: 0, reelRanges: [], reelCount: 0), 0)
        XCTAssertEqual(ReelTimelineNSView.dropReelIndex(atTime: 0, reelRanges: [], reelCount: 3), 2,
                       "reels with no length yet: the last one")
    }
}
