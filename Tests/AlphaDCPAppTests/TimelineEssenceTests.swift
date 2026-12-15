import XCTest
import AppKit
import SwiftUI
import Combine
import AlphaSubDCPRead
import AlphaDCPKit
@testable import AlphaDCPApp

/// #30: clip names fitted to their clips, and the pointer into the Assets.
@MainActor
final class TimelineEssenceTests: XCTestCase {

    // MARK: Names cut in the middle

    /// One point per character, so widths are counts.
    private func fit(_ text: String, _ width: CGFloat) -> String {
        TimelineLabelFitter.middleTruncated(text, toFit: width) { CGFloat($0.count) }
    }

    func testANameThatFitsIsWhole() {
        XCTAssertEqual(fit("Reel_1", 6), "Reel_1")
        XCTAssertEqual(fit("Reel_1", 40), "Reel_1")
    }

    /// The start says what it is, the end which version: both stay.
    func testALongNameKeepsBothEnds() {
        let fitted = fit("Feature_EN_51_reel3_final_v2", 11)
        XCTAssertEqual(fitted, "Featu…al_v2")
        XCTAssertEqual(fitted.count, 11)
    }

    /// Never wider than the clip, whatever the width.
    func testNeverWiderThanTheRoom() {
        let name = "Feature_EN_51_reel3_final_v2"
        for width in 0...40 {
            let fitted = fit(name, CGFloat(width))
            XCTAssertLessThanOrEqual(fitted.count, width, "width \(width)")
        }
    }

    /// Too narrow for two characters and the ellipsis: no label at all,
    /// rather than a lone "…".
    func testTooNarrowIsEmpty() {
        XCTAssertEqual(fit("Feature_EN_51", 2), "")
        XCTAssertEqual(fit("Feature_EN_51", 3), "F…1")
    }

    /// The real font: the fitted label measures within the room, and a clip
    /// that keeps its width is fitted once.
    func testTheFitterMeasuresOnceAWidth() {
        let font = NSFont.systemFont(ofSize: 10, weight: .semibold)
        let fitter = TimelineLabelFitter(font: font)
        let name = "Feature_EN_51_reel3_final_v2.mxf"
        let fitted = fitter.fit(name, width: 60)
        XCTAssertTrue(fitted.text.contains("…"))
        XCTAssertLessThanOrEqual(TimelineDrawing.size(of: fitted.text, font: font).width, 60)
        XCTAssertEqual(fitted.width, TimelineDrawing.size(of: fitted.text, font: font).width,
                       "measured once, with the fit")
        for _ in 0..<100 { _ = fitter.fit(name, width: 60.4) }
        XCTAssertEqual(fitter.computed, 1, "the same whole-point width is a cache read")
        _ = fitter.fit(name, width: 80)
        XCTAssertEqual(fitter.computed, 2)
        XCTAssertEqual(fitter.fit(name, width: 0), .empty)
    }

    /// A full generation does not drop the labels in use: the next read of
    /// one carries it over, without fitting it again.
    func testTheCacheIsNeverWipedUnderTheLabelsInUse() {
        let fitter = TimelineLabelFitter(font: .systemFont(ofSize: 10))
        _ = fitter.fit("In use", width: 30)
        for width in 0..<(TimelineLabelFitter.generationSize * 3 / 2) {
            _ = fitter.fit("Zooming", width: CGFloat(40 + width))
            _ = fitter.fit("In use", width: 30)
        }
        XCTAssertEqual(fitter.computed, 1 + TimelineLabelFitter.generationSize * 3 / 2)
    }

    // MARK: The follow

    /// Playing with the playhead followed moves the window every frame. The
    /// clips keep their widths, so after the first draw no label is fitted
    /// or measured again — not even those of the clips cut by the edge.
    func testAFollowedPlaybackFitsNoLabelAgain() throws {
        func ref(_ kind: DCPAssetKind, _ frames: Int) -> DCPAssetRef {
            DCPAssetRef(kind: kind, editRateNum: 24, intrinsicDuration: frames, duration: frames,
                        filePath: "/nonexistent/\(UUID()).mxf")
        }
        let lengths = [2400, 600, 1200, 2400]
        let reels = lengths.map { DCPReel(picture: ref(.picture, $0), sound: ref(.sound, $0),
                                          subtitle: ref(.subtitle, $0)) }
        let composition = DCPComposition(standard: .smpte, title: "T", reels: reels)
        let essences = lengths.indices.map { i in
            DCPReelEssences(picture: DCPReelEssence(binItemID: UUID(), name: "Picture_reel\(i)_final_version_two"),
                            sound: DCPReelEssence(binItemID: UUID(), name: "Sound_reel\(i)_51_final_version_two"),
                            subtitle: DCPReelEssence(binItemID: UUID(), name: "Subtitle_reel\(i)_fr_final"))
        }
        let size = CGSize(width: 900, height: 260)
        let view = ReelTimelineView(composition: composition, markerSets: [:], cuesForTimeline: [],
                                    cueTextsForTimeline: [], waveformPeaks: nil, selection: .constant([]),
                                    visibleStart: .constant(0), visibleDuration: .constant(60),
                                    timeProvider: { 0 }, allowsMarkers: true, reelEssences: essences)
            .frame(width: size.width, height: size.height)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil }
        let hosting = NSHostingView(rootView: view)
        hosting.frame = NSRect(origin: .zero, size: size)
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        let canvas = try XCTUnwrap(Self.find(ReelTimelineNSView.self, in: hosting))
        let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        let fitter = canvas.labelFitterForTests
        let first = fitter.computed
        XCTAssertGreaterThan(first, 0, "the first draw fits the labels on screen")
        // 240 frames of following at 24 fps: the window slides a frame each.
        for frame in 1...240 {
            canvas.visibleStart = Double(frame) / 24
            canvas.inputsDidChange()
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
        }
        XCTAssertEqual(fitter.computed, first, "no label fitted again while the clips keep their widths")
    }

    private static func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        if let match = view as? T { return match }
        for sub in view.subviews { if let match = find(type, in: sub) { return match } }
        return nil
    }

    // MARK: The pointer into the Assets

    func testLeavingAnotherRowKeepsTheLitOne() {
        let link = AssetLink()
        let a = UUID(), b = UUID()
        link.hover(a)
        link.hover(b)
        link.endHover(a)
        XCTAssertEqual(link.hoveredID, b)
        link.endHover(b)
        XCTAssertNil(link.hoveredID)
    }

    /// A click on a clip selects the row and says so once, so the window
    /// leaves the inspector where it is; the next selection is the
    /// operator's own again.
    func testAClickedClipSelectsWithoutTakingTheInspector() {
        let model = AlphaDCPModel()
        let link = model.assetLink
        let id = UUID()
        link.select(id, in: model)
        XCTAssertEqual(model.selectedBinItemID, id)
        XCTAssertTrue(link.takeSelectionFromLink())
        XCTAssertFalse(link.takeSelectionFromLink())
        XCTAssertEqual(link.revealID, id)
    }

    /// The row lit for a clip hears its own changes, and only those.
    func testARowHearsOnlyItsOwnHover() {
        let link = AssetLink()
        let a = UUID(), b = UUID(), c = UUID()
        var heard: [UUID: [Bool]] = [:]
        var tokens: [AnyCancellable] = []
        for id in [a, b, c] {
            tokens.append(link.isLit(id).sink { heard[id, default: []].append($0) })
        }
        link.hover(a)
        link.hover(b)
        link.hover(nil)
        XCTAssertEqual(heard[a], [false, true, false])
        XCTAssertEqual(heard[b], [false, true, false])
        XCTAssertEqual(heard[c], [false], "a row the pointer never crossed is never redrawn")
        _ = tokens
    }

    /// The Bin scrolls only to a row it does not show, and coming back to
    /// Assets shows the row pointed at, else the selection.
    func testTheBinScrollsOnlyToARowOutOfView() {
        let rows = BinVisibleRows()
        let a = UUID(), b = UUID()
        rows.appeared(a)
        XCTAssertFalse(rows.needsScroll(to: a))
        XCTAssertTrue(rows.needsScroll(to: b))
        rows.disappeared(a)
        XCTAssertTrue(rows.needsScroll(to: a))
        XCTAssertEqual(BinVisibleRows.rowToShow(revealed: a, selected: b), a)
        XCTAssertEqual(BinVisibleRows.rowToShow(revealed: nil, selected: b), b)
        XCTAssertNil(BinVisibleRows.rowToShow(revealed: nil, selected: nil))
    }

    // MARK: Panels using the selection

    private func projectWithSubtitleAndPicture() -> (AlphaDCPModel, subtitle: UUID, picture: UUID) {
        let model = AlphaDCPModel()
        model.createProject(title: "Test", profile: .smpteBv21, fps: 25)
        let store = model.store!
        let subtitle = store.addEmptySource(name: "FR", language: "fr")
        let picture = store.addPoolAsset(DCPPoolAsset(name: "PICTURE.mxf", kind: .picture,
                                                      path: "/tmp/AlphaDCPTests/PICTURE.mxf"))
        return (model, subtitle, picture)
    }

    /// Reformat on screen and about the selected subtitle: a click on a
    /// picture clip points at its row and leaves the selection — and so
    /// Reformat's target — where it was.
    func testAClipClickLeavesReformatsTarget() {
        let (model, subtitle, picture) = projectWithSubtitleAndPicture()
        model.selectedBinItemID = subtitle
        let link = model.assetLink
        link.reformatShown = true
        let before = model.reformatTargetResolution()
        guard case .target = before else { return XCTFail("the subtitle is Reformat's target") }
        XCTAssertEqual(link.select(picture, in: model), .reveal)
        XCTAssertEqual(model.selectedBinItemID, subtitle)
        XCTAssertEqual(model.reformatTargetResolution(), before)
        XCTAssertEqual(link.revealedID, picture, "lit like a hover")
        XCTAssertFalse(link.takeSelectionFromLink())
        // Kept until the next selection.
        model.selectedBinItemID = subtitle
        link.selectionChanged()
        XCTAssertNil(link.revealedID)
    }

    /// Reformat closed, the same click selects, as asked.
    func testWithoutReformatAClipClickSelects() {
        let (model, subtitle, picture) = projectWithSubtitleAndPicture()
        model.selectedBinItemID = subtitle
        model.assetLink.reformatShown = false
        XCTAssertEqual(model.assetLink.select(picture, in: model), .select)
        XCTAssertEqual(model.selectedBinItemID, picture)
        XCTAssertNil(model.assetLink.revealedID)
    }

    /// Reformat on screen but about the Subtitles tab's track (the selection
    /// is no subtitle): a click that leaves the target as it is selects.
    func testAClickThatLeavesReformatAloneSelects() {
        let (model, subtitle, picture) = projectWithSubtitleAndPicture()
        let other = model.store!.addPoolAsset(DCPPoolAsset(name: "OTHER.mxf", kind: .picture,
                                                           path: "/tmp/AlphaDCPTests/OTHER.mxf"))
        model.inspectedSubtitleSourceID = subtitle
        model.selectedBinItemID = picture
        model.assetLink.reformatShown = true
        XCTAssertEqual(model.assetLink.select(other, in: model), .select)
        XCTAssertEqual(model.selectedBinItemID, other)
    }

    /// A name typed in Inspect would be dropped by a change of selection:
    /// while it is typed, a clip click only points.
    func testANameTypedInInspectHoldsTheSelection() {
        let (model, subtitle, picture) = projectWithSubtitleAndPicture()
        model.selectedBinItemID = picture
        model.assetLink.setHold(AssetInspector.nameHold, true)
        XCTAssertEqual(model.assetLink.select(subtitle, in: model), .reveal)
        XCTAssertEqual(model.selectedBinItemID, picture)
        model.assetLink.setHold(AssetInspector.nameHold, false)
        XCTAssertEqual(model.assetLink.select(subtitle, in: model), .select)
    }

    /// "Inspect" on a clip honours the same hold: with a name typed in
    /// Inspect, the row is only pointed at, the selection stays and the
    /// inspector is not to be switched; without it, the row is selected and
    /// Inspect may open.
    func testInspectOnAClipDoesNotDropANameBeingTyped() {
        let (model, subtitle, picture) = projectWithSubtitleAndPicture()
        model.selectedBinItemID = picture
        model.assetLink.setHold(AssetInspector.nameHold, true)
        XCTAssertFalse(model.assetLink.inspect(subtitle, in: model))
        XCTAssertEqual(model.selectedBinItemID, picture)
        XCTAssertEqual(model.assetLink.revealedID, subtitle)
        model.assetLink.setHold(AssetInspector.nameHold, false)
        XCTAssertTrue(model.assetLink.inspect(subtitle, in: model))
        XCTAssertEqual(model.selectedBinItemID, subtitle)
    }

    /// Clicking the clip of the row already selected changes nothing, so no
    /// flag is left to swallow the operator's next click — but the row is
    /// still brought into view.
    func testClickingTheSelectedRowAgainLeavesNoFlag() {
        let model = AlphaDCPModel()
        let id = UUID()
        model.selectedBinItemID = id
        let serial = model.assetLink.revealSerial
        model.assetLink.select(id, in: model)
        XCTAssertFalse(model.assetLink.takeSelectionFromLink())
        XCTAssertEqual(model.assetLink.revealSerial, serial + 1)
    }
}
