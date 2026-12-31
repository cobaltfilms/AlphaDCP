import XCTest
import AVFoundation
import AlphaSubDCPRead
import AlphaSubDCPWrite
import AlphaSubJ2K
import AlphaSubColor
@testable import AlphaDCPKit

/// The picture data rate lives on the project, so a re-export makes the same
/// picture — and a project saved before the setting existed still opens.
///
/// With none chosen, a project made now takes the default of each picture's
/// container: 110 Mb/s in 2K, 245 Mb/s in 4K (Paul, 2026-12-30). A project
/// saved before stays at DCI's 250.
final class PictureBitRateTests: XCTestCase {

    /// The options as a project saved before a given key existed has them.
    private func saved(without keys: [String], from options: DCPPackagingOptions = DCPPackagingOptions()) throws
        -> DCPPackagingOptions {
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(options)) as! [String: Any]
        for key in keys { json.removeValue(forKey: key) }
        return try JSONDecoder().decode(DCPPackagingOptions.self,
                                        from: JSONSerialization.data(withJSONObject: json))
    }

    func testAProjectWithoutTheSettingOpensAtTheCeiling() throws {
        let options = try saved(without: ["pictureBitRateMbps", "pictureBitRateFollowsContainer"])
        XCTAssertNil(options.pictureBitRateMbps)
        XCTAssertNil(options.pictureBitRateFollowsContainer)
        XCTAssertEqual(options.pictureBitRate(for: .k2), 250_000_000)
        XCTAssertEqual(options.pictureBitRate(for: .k4), 250_000_000)
    }

    /// Saved by every version up to 1.6.15 with the slider never touched:
    /// the rate is absent, and so is the newer key. Made again after an
    /// update, its package is the one it was.
    func testAProjectSavedBeforeTheDefaultFollowedTheContainerKeepsItsRate() throws {
        var old = DCPPackagingOptions()
        old.pictureBitRateMbps = nil
        let options = try saved(without: ["pictureBitRateFollowsContainer"], from: old)
        XCTAssertEqual(options.pictureMbps(for: .k2), 250)
        XCTAssertEqual(options.pictureMbps(for: .k4), 250)

        var project = DCPProject(title: "Old")
        project.packaging = options
        XCTAssertEqual(project.shownPictureBitRateMbps, 250)
        XCTAssertFalse(project.pictureBitRateIsTheContainersDefault)
    }

    func testAProjectMadeNowTakesTheRateOfThePicturesContainer() {
        let options = DCPProject(title: "New").packaging
        XCTAssertNil(options.pictureBitRateMbps, "nothing is chosen for the operator")
        XCTAssertEqual(options.pictureBitRate(for: .k2), 110_000_000)
        XCTAssertEqual(options.pictureBitRate(for: .k4), 245_000_000)
    }

    func testThatAProjectFollowsTheContainerSurvivesSaving() throws {
        let back = try JSONDecoder().decode(DCPPackagingOptions.self,
                                            from: JSONEncoder().encode(DCPPackagingOptions()))
        XCTAssertEqual(back.pictureBitRateFollowsContainer, true)
        XCTAssertEqual(back.pictureMbps(for: .k2), 110)
        XCTAssertEqual(back.pictureMbps(for: .k4), 245)
    }

    /// The slider sets one rate, and it is every picture's.
    func testAChosenRateIsEveryPicturesAndIsHeldInsideDCIsRange() {
        var options = DCPPackagingOptions()
        options.pictureBitRateMbps = 125
        XCTAssertEqual(options.pictureBitRate(for: .k2), 125_000_000)
        XCTAssertEqual(options.pictureBitRate(for: .k4), 125_000_000)
        options.pictureBitRateMbps = 0
        XCTAssertEqual(options.pictureBitRate(for: .k2), 1_000_000, "no picture is made of nothing")
        options.pictureBitRateMbps = 400
        XCTAssertEqual(options.pictureBitRate(for: .k4), 250_000_000, "DCI's ceiling")
    }

    func testTheRateSurvivesSaving() throws {
        var options = DCPPackagingOptions()
        options.pictureBitRateMbps = 80
        let back = try JSONDecoder().decode(DCPPackagingOptions.self, from: JSONEncoder().encode(options))
        XCTAssertEqual(back.pictureBitRateMbps, 80)
    }

    // MARK: What the export window shows

    private func source(_ container: DCIContainer) -> DCPPictureSource {
        DCPPictureSource(name: "Film", path: "/tmp/film.mov", sourceWidth: 1920, sourceHeight: 1080,
                         sourceFrameRate: 24, durationSeconds: 10,
                         container: container, aspect: .flat, colorSpace: .rec709, adaptation: .bradford,
                         rateHandling: .conform, crop: nil)
    }

    func testTheWindowShowsTheDefaultOfTheProjectsPictures() {
        var project = DCPProject(title: "New")
        XCTAssertEqual(project.shownPictureBitRateMbps, 110, "no picture yet")
        XCTAssertTrue(project.pictureBitRateIsTheContainersDefault)

        project.pictureSources = [source(.k2)]
        XCTAssertEqual(project.shownPictureBitRateMbps, 110)
        project.pictureSources = [source(.k4)]
        XCTAssertEqual(project.shownPictureBitRateMbps, 245)
        // One value cannot say both: the 4K one shows, the window's
        // sentence gives the rule, and each picture is made at its own.
        project.pictureSources = [source(.k2), source(.k4)]
        XCTAssertEqual(project.shownPictureBitRateMbps, 245)
        XCTAssertEqual(project.packaging.pictureMbps(for: .k2), 110)
    }

    /// Seen on screen, 2026-12-30: a project whose one reel held a 2K video
    /// showed 245 because a 4K video sat unused in Assets — and encoded its
    /// picture at 110.
    func testA4KVideoOnNoReelDoesNotSetWhatTheWindowShows() {
        var project = DCPProject(title: "New")
        let small = source(.k2), large = source(.k4)
        project.pictureSources = [small, large]
        XCTAssertEqual(project.shownPictureBitRateMbps, 245, "none placed yet: every linked picture counts")

        var reel = DCPReel()
        reel.picture = small.assetRef(editRateNum: 24, editRateDen: 1, reelDuration: 0)
        project.compositions = [DCPComposition(uuid: UUID(), standard: .smpte, title: "A",
                                               contentKind: "feature", reels: [reel])]
        XCTAssertEqual(project.shownPictureBitRateMbps, 110, "the picture on the reel is 2K")

        var second = DCPReel()
        second.picture = large.assetRef(editRateNum: 24, editRateDen: 1, reelDuration: 0)
        project.compositions[0].reels.append(second)
        XCTAssertEqual(project.shownPictureBitRateMbps, 245, "one of the pictures on reels is 4K")
    }

    /// An export writes the first CPL's picture for every CPL
    /// (`DCPSharedEssence`): a 4K video on another CPL's reels is not encoded.
    func testThePicturesOfAnotherCPLDoNotSetWhatTheWindowShows() {
        var project = DCPProject(title: "New")
        let small = source(.k2), large = source(.k4)
        project.pictureSources = [small, large]
        var first = DCPReel(), other = DCPReel()
        first.picture = small.assetRef(editRateNum: 24, editRateDen: 1, reelDuration: 0)
        other.picture = large.assetRef(editRateNum: 24, editRateDen: 1, reelDuration: 0)
        project.compositions = [
            DCPComposition(uuid: UUID(), standard: .smpte, title: "A", contentKind: "feature", reels: [first]),
            DCPComposition(uuid: UUID(), standard: .smpte, title: "B", contentKind: "feature", reels: [other]),
        ]
        XCTAssertEqual(project.shownPictureBitRateMbps, 110)
    }

    // MARK: What the encoder is given

    /// The mistake this is here for: one rate for the whole export, taken
    /// from the first picture or from a fixed container.
    func testEachLinkedPictureIsEncodedAtItsOwnContainersRate() {
        var project = DCPProject(title: "New")
        let small = source(.k2), large = source(.k4)
        project.pictureSources = [small, large]
        XCTAssertEqual(DCPSourceMaterializer.pictureBitRate(of: small, in: project), 110_000_000)
        XCTAssertEqual(DCPSourceMaterializer.pictureBitRate(of: large, in: project), 245_000_000)

        project.packaging.pictureBitRateMbps = 180
        XCTAssertEqual(DCPSourceMaterializer.pictureBitRate(of: small, in: project), 180_000_000)
        XCTAssertEqual(DCPSourceMaterializer.pictureBitRate(of: large, in: project), 180_000_000)

        project.packaging.pictureBitRateMbps = nil
        project.packaging.pictureBitRateFollowsContainer = nil      // as a project saved earlier
        XCTAssertEqual(DCPSourceMaterializer.pictureBitRate(of: small, in: project), 250_000_000)
        XCTAssertEqual(DCPSourceMaterializer.pictureBitRate(of: large, in: project), 250_000_000)
    }

    /// Ten seconds of each: the space asked for is each picture at its own
    /// rate, not both at one.
    func testTheSpaceEstimateCountsEachPictureAtItsOwnRate() {
        var project = DCPProject(title: "New")
        let small = source(.k2), large = source(.k4)
        project.pictureSources = [small, large]
        var first = DCPReel(), second = DCPReel()
        first.picture = small.assetRef(editRateNum: 24, editRateDen: 1, reelDuration: 0)
        second.picture = large.assetRef(editRateNum: 24, editRateDen: 1, reelDuration: 0)
        let composition = DCPComposition(uuid: UUID(), standard: .smpte, title: "A",
                                         contentKind: "feature", reels: [first, second])
        let expected = 10.0 * (110_000_000 + 245_000_000) / 8 * 1.03
        XCTAssertEqual(Double(DCPSourceMaterializer.estimatedBytes(for: composition, in: project, rewrap: false)),
                       expected, accuracy: 1)
    }

    // MARK: Through the project file

    private func roundTrip(_ project: DCPProject) throws -> DCPProject {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("rate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("Film.alphadcp")
        try DCPProjectArchive.write(project: project, embeddedTracks: [:], to: url)
        return try DCPProjectArchive.open(from: url).project
    }

    /// A project of an earlier version, opened and saved by this one, is not
    /// given the key on the way: it stays at 250 however often it is saved.
    func testAnEarlierProjectStaysAt250ThroughOpenAndSave() throws {
        var old = DCPProject(title: "Old")
        old.packaging.pictureBitRateFollowsContainer = nil
        let once = try roundTrip(old)
        XCTAssertNil(once.packaging.pictureBitRateFollowsContainer)
        let twice = try roundTrip(once)
        XCTAssertNil(twice.packaging.pictureBitRateFollowsContainer)
        XCTAssertNil(twice.packaging.pictureBitRateMbps)
        XCTAssertEqual(twice.packaging.pictureMbps(for: .k2), 250)
        XCTAssertEqual(twice.packaging.pictureMbps(for: .k4), 250)
    }

    func testAProjectMadeNowKeepsItsDefaultsThroughOpenAndSave() throws {
        let back = try roundTrip(try roundTrip(DCPProject(title: "New")))
        XCTAssertEqual(back.packaging.pictureBitRateFollowsContainer, true)
        XCTAssertNil(back.packaging.pictureBitRateMbps)
        XCTAssertEqual(back.packaging.pictureMbps(for: .k2), 110)
        XCTAssertEqual(back.packaging.pictureMbps(for: .k4), 245)
    }

    func testAChosenRateIsWhatTheWindowShows() {
        var project = DCPProject(title: "New")
        project.pictureSources = [source(.k4)]
        project.packaging.pictureBitRateMbps = 180
        XCTAssertEqual(project.shownPictureBitRateMbps, 180)
        XCTAssertFalse(project.pictureBitRateIsTheContainersDefault)
    }
}
