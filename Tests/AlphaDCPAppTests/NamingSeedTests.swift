import XCTest
import AlphaSubDCPNaming
@testable import AlphaDCPApp

/// The naming helper seeded from an imported name writes the language field
/// back as it came: the subtitle part in its own case (a lower-case code is
/// burned-in subtitles) and the caption suffix.
@MainActor
final class NamingSeedTests: XCTestCase {

    private func reexported(_ imported: String) -> String {
        let naming = ISDCFNameModel()
        naming.seed(from: imported)
        return naming.builder(standard: .smpte, packageType: "OV", fallbackTitle: "ExampleFilm").build()
    }

    func testTheSubtitleCaseAndCaptionsComeBack() {
        let name = "ExampleFilm_FTR_F-185_EN-fr-CCAP_BE_51_2K_ALS_20261214_ALS_SMPTE_OV"
        XCTAssertTrue(reexported(name).contains("_EN-fr-CCAP_"), reexported(name))
    }

    func testSeveralSubtitleCodesComeBackAsWritten() {
        for field in ["EN-FR-NL", "EN-FR+nl"] {
            let name = "ExampleFilm_FTR_F-185_\(field)_BE_51_2K_ALS_20261214_ALS_SMPTE_OV"
            XCTAssertTrue(reexported(name).contains("_\(field)_"), reexported(name))
        }
    }

    /// Typed by hand, a lower-case code is still upper-cased; a new project
    /// forgets what the last one was seeded with.
    func testATypedCodeIsUpperCasedAndResetForgetsTheSeed() {
        let naming = ISDCFNameModel()
        naming.seed(from: "ExampleFilm_FTR_F-185_EN-fr-OCAP_BE_51_2K_ALS_20261214_ALS_SMPTE_OV")
        naming.reset()
        XCTAssertFalse(naming.preservesSubtitleCase)
        XCTAssertEqual(naming.captions, "")
        naming.subtitleLanguage = "fr"
        let built = naming.builder(standard: .smpte, packageType: "OV", fallbackTitle: "ExampleFilm").build()
        XCTAssertTrue(built.contains("-FR_"), built)
        XCTAssertFalse(built.contains("OCAP"), built)
    }
}
