import XCTest
import AlphaSubCore
import AlphaSubDCPRead
@testable import AlphaDCPKit

// MARK: - Which picture geometry a package states
//
// ST 429-16 carries the stored raster and the active rectangle as two separate
// elements. They were resolved in two places that disagreed — the planner read
// only the project metadata's STORED pair and wrote it into both elements, the
// authoring panel read only the picture asset's ScreenAspectRatio and ignored
// the metadata entirely — so an imported package's active area was replaced on
// re-export and an operator's edit could be discarded depending on which button
// they pressed.

final class PictureAreaResolutionTests: XCTestCase {

    private func composition(aspect: String?) -> DCPComposition {
        var picture = DCPAssetRef(kind: .picture, editRateNum: 24,
                                  intrinsicDuration: 240, duration: 240)
        picture.filePath = "/tmp/picture.mxf"
        picture.aspectRaw = aspect
        return DCPComposition(standard: .smpte, title: "T",
                              reels: [DCPReel(picture: picture)])
    }

    func testStatedMetadataWins() {
        var meta = DCPCPLMetadata()
        meta.mainPictureStoredWidth = 2048
        meta.mainPictureStoredHeight = 858
        meta.mainPictureActiveWidth = 1998
        meta.mainPictureActiveHeight = 858

        let areas = DCPExportPlanner.pictureAreas(metadata: meta,
                                                  composition: composition(aspect: "2048 858"))
        XCTAssertEqual(areas.storedWidth, 2048)
        XCTAssertEqual(areas.activeWidth, 1998,
                       "a stated active area must survive — it is not the raster")
        XCTAssertEqual(areas.activeHeight, 858)
    }

    /// Most SMPTE 429 packages and every InterOp one carry no 429-16 metadata
    /// asset, so the CPL states nothing. The picture asset still declares its
    /// geometry, and that is a fact about this package rather than a guess.
    func testFallsBackToTheAssetsOwnDeclaration() {
        let areas = DCPExportPlanner.pictureAreas(metadata: DCPCPLMetadata(),
                                                  composition: composition(aspect: "2048 858"))
        XCTAssertEqual(areas.storedWidth, 2048)
        XCTAssertEqual(areas.storedHeight, 858)
        XCTAssertEqual(areas.activeWidth, 2048)
        XCTAssertEqual(areas.activeHeight, 858)
    }

    /// A decimal ScreenAspectRatio says nothing about pixels. 429-16 wants the
    /// element omitted rather than filled with a guess.
    func testADecimalAspectRatioYieldsNothing() {
        let areas = DCPExportPlanner.pictureAreas(metadata: DCPCPLMetadata(),
                                                  composition: composition(aspect: "1.85"))
        XCTAssertNil(areas.storedWidth)
        XCTAssertNil(areas.activeWidth)
    }

    func testNoPictureAtAllYieldsNothing() {
        let areas = DCPExportPlanner.pictureAreas(metadata: DCPCPLMetadata(), composition: nil)
        XCTAssertNil(areas.storedWidth)
        XCTAssertNil(areas.activeHeight)
    }

    /// Half a rectangle is not a rectangle.
    func testAHalfStatedPairIsNotUsed() {
        var meta = DCPCPLMetadata()
        meta.mainPictureStoredWidth = 2048       // no height
        let areas = DCPExportPlanner.pictureAreas(metadata: meta,
                                                  composition: composition(aspect: nil))
        XCTAssertNil(areas.storedWidth)
    }

    /// The stored area is stated, the active one is not — the DCI convention,
    /// and what every package written before the two were told apart said.
    func testActiveFallsBackToStored() {
        var meta = DCPCPLMetadata()
        meta.mainPictureStoredWidth = 1998
        meta.mainPictureStoredHeight = 1080
        let areas = DCPExportPlanner.pictureAreas(metadata: meta,
                                                  composition: composition(aspect: nil))
        XCTAssertEqual(areas.activeWidth, 1998)
        XCTAssertEqual(areas.activeHeight, 1080)
    }
}

// MARK: - The CPL's AnnotationText is not a second name

final class AnnotationFollowsTitleTests: XCTestCase {

    func testEditingTheTitleCarriesTheAnnotationWithIt() {
        let store = DCPProjectStore(project: DCPProject(title: "T", standard: .smpte))
        store.updateCPLMetadata { $0.contentTitleText = "FILM_FTR_S_EN-XX_2K_20260826_CBT_SMPTE_OV" }
        XCTAssertEqual(store.project.cplMetadata.annotationText,
                       store.project.cplMetadata.contentTitleText,
                       "ClairMeta fails a CPL whose AnnotationText differs from its ContentTitleText")
    }

    func testAnAnnotationCannotBeLeftBehindByALaterTitleEdit() {
        let store = DCPProjectStore(project: DCPProject(title: "T", standard: .smpte))
        store.updateCPLMetadata { $0.contentTitleText = "FIRST" }
        store.updateCPLMetadata { $0.contentTitleText = "SECOND" }
        XCTAssertEqual(store.project.cplMetadata.annotationText, "SECOND")
        XCTAssertTrue(store.project.cplMetadata.annotationMatchesTitle)
    }

    func testClearingTheTitleClearsTheAnnotation() {
        let store = DCPProjectStore(project: DCPProject(title: "T", standard: .smpte))
        store.updateCPLMetadata { $0.contentTitleText = "FILM" }
        store.updateCPLMetadata { $0.contentTitleText = nil }
        XCTAssertNil(store.project.cplMetadata.annotationText)
    }
}
