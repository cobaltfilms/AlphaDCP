import XCTest
import AlphaSubCore
import AlphaSubDCPWrite
import AlphaDCPKit
@testable import AlphaDCPApp

/// The Metadata tab's territory note reads the naming helper. Right after an
/// import the helper had not read the package's name yet, and the note said
/// its INT default ("001 (International)") for a package named …_BE_….
@MainActor
final class ReleaseTerritoryNoteTests: XCTestCase {

    private let packageName = "Untouched_SHR_F_FR-FR_BE_51_2K_CBF_20261110_CBF_IOP_OV"

    private func imported() throws -> AlphaDCPModel {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("alphadcp-territory-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        var track = Track(name: "FR", language: "fr")
        track.frameRate = .fps24
        track.subtitles = [Subtitle(startTime: Timecode.fromSeconds(1, frameRate: .fps24),
                                    endTime: Timecode.fromSeconds(3, frameRate: .fps24),
                                    textBlocks: [TextBlock(plainText: "Bonjour")])]
        let request = DCPPackageWriter.Request(packageName: packageName, contentKind: "short",
                                               reels: [DCPPackageWriter.ReelSubtitles(track: track)],
                                               frameRate: .fps24)
        let model = AlphaDCPModel()
        XCTAssertTrue(model.importDCP(at: try DCPPackageWriter.write(request, into: directory).packageURL))
        return model
    }

    func testTheNoteSaysNothingOfTheNameUntilTheHelperHasReadItThenTheRealTerritory() throws {
        let model = try imported()
        let first = model.store?.project.compositions.first?.title
        XCTAssertEqual(first, packageName)
        // Not read yet: whatever the helper holds is not this package's.
        if model.naming.seededFrom != first {
            XCTAssertNil(ReleaseTerritoryNote.helperTerritory(model.naming, packageNameSource: first))
        }
        model.prepareNamingForExport()
        XCTAssertEqual(ReleaseTerritoryNote.helperTerritory(model.naming, packageNameSource: first), "BE")
    }

    func testAnotherProjectsTerritoryIsNotThisOnes() {
        let naming = ISDCFNameModel()
        naming.seed(from: "Other_FTR_F_FR-XX_FR_51_2K_CBF_20261110_CBF_IOP_OV")
        XCTAssertEqual(naming.territory, "FR")
        XCTAssertNil(ReleaseTerritoryNote.helperTerritory(naming, packageNameSource: packageName))
        XCTAssertNil(ReleaseTerritoryNote.helperTerritory(ISDCFNameModel(), packageNameSource: packageName),
                     "the helper's INT default was shown as the package's territory")
    }

    /// With the naming helper open on CPL 2, the Metadata tab appearing must
    /// not re-read CPL 1 into it.
    func testTheTabLeavesAnOpenNamingHelperAlone() throws {
        let model = try imported()
        let store = try XCTUnwrap(model.store)
        var second = try XCTUnwrap(store.project.compositions.first)
        second.uuid = UUID()
        second.title = "Other_FTR_F_FR-FR_FR_51_2K_CBF_20261110_CBF_IOP_OV"
        store.replaceCompositions(store.project.compositions + [second])
        model.openNamingHelper(for: .composition(second.uuid))
        XCTAssertNotNil(model.namingRequest)
        XCTAssertEqual(model.naming.seededFrom, second.title)

        ReleaseTerritoryNote.prepareNaming(model)
        XCTAssertEqual(model.naming.seededFrom, second.title)
        XCTAssertEqual(model.naming.territory, "FR")

        model.namingRequest = nil
        ReleaseTerritoryNote.prepareNaming(model)
        XCTAssertEqual(model.naming.seededFrom, packageName)
    }
}
