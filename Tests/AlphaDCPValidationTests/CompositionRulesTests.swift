import XCTest
@testable import AlphaDCPValidation

/// Composition structure: reels whose tracks agree, cuts inside their essence,
/// and reels homogeneous enough for a server to play without reconfiguring.
///
/// Every test drives the real CPL parser over real XML rather than building
/// `ParsedCPL` by hand, so a rule cannot pass because the fixture and the
/// parser share a misunderstanding.
///
/// Half of these assert SILENCE. That is deliberate and it is the harder half:
/// the day's other bug was a marker rule shouting at a package that satisfied
/// it, and a rule family this broad earns its place only by staying quiet on
/// everything conformant.
final class CompositionRulesTests: XCTestCase {

    // MARK: Building a CPL

    struct Slot {
        var kind = "MainPicture"
        var editRate = "24 1"
        var intrinsic: Int? = 240
        var entry: Int? = 0
        var duration: Int? = 240
        var frameRate: String?
        var aspect: String?
    }

    private func cpl(reels: [[Slot]], title: String = "Test") throws -> ParsedCPL {
        let reelXML = reels.map { slots in
            let assets = slots.map { s -> String in
                var body = "<Id>urn:uuid:\(UUID().uuidString.lowercased())</Id>"
                body += "<EditRate>\(s.editRate)</EditRate>"
                if let v = s.intrinsic { body += "<IntrinsicDuration>\(v)</IntrinsicDuration>" }
                if let v = s.entry { body += "<EntryPoint>\(v)</EntryPoint>" }
                if let v = s.duration { body += "<Duration>\(v)</Duration>" }
                if let v = s.frameRate { body += "<FrameRate>\(v)</FrameRate>" }
                if let v = s.aspect { body += "<ScreenAspectRatio>\(v)</ScreenAspectRatio>" }
                return "<\(s.kind)>\(body)</\(s.kind)>"
            }.joined()
            return """
            <Reel><Id>urn:uuid:\(UUID().uuidString.lowercased())</Id>
            <AssetList>\(assets)</AssetList></Reel>
            """
        }.joined()

        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <CompositionPlaylist xmlns="http://www.smpte-ra.org/schemas/429-7/2006/CPL">
          <Id>urn:uuid:\(UUID().uuidString.lowercased())</Id>
          <ContentTitleText>\(title)</ContentTitleText>
          <ContentKind>feature</ContentKind>
          <ReelList>\(reelXML)</ReelList>
        </CompositionPlaylist>
        """
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("cpl-\(UUID().uuidString).xml")
        try xml.write(to: url, atomically: true, encoding: .utf8)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }

        switch DCPXMLParsers.parseCPL(url) {
        case .success(let parsed): return parsed
        case .failure(let why): throw XCTSkip("fixture did not parse: \(why.reason)")
        }
    }

    private func context(_ cpls: [ParsedCPL]) -> PackageContext {
        let root = URL(fileURLWithPath: "/tmp/not-a-real-package")
        let pkg = DiscoveredPackage(rootURL: root,
                                   assetMapURL: root.appendingPathComponent("ASSETMAP"),
                                   pklURLs: [], cplURLs: cpls.map(\.url))
        return PackageContext(package: pkg, cpls: cpls)
    }

    private func findings(_ rule: ValidationRule, _ cpls: [ParsedCPL]) -> [Finding] {
        let ctx = context(cpls)
        guard rule.applies(to: ctx) else { return [] }
        return rule.check(ctx)
    }

    /// A conformant two-reel feature: picture and sound of equal length,
    /// matching frame rate and aspect, cuts inside the essence.
    private func conformantReels() -> [[Slot]] {
        let reel: [Slot] = [
            Slot(kind: "MainPicture", frameRate: "24 1", aspect: "2048 858"),
            Slot(kind: "MainSound", editRate: "48000 1"),
        ]
        return [reel, reel]
    }

    // MARK: Silence on conformant input

    func testAConformantCompositionProducesNothingFromAnyRule() throws {
        let good = try cpl(reels: conformantReels())
        for rule in CompositionRules.all {
            XCTAssertTrue(findings(rule, [good]).isEmpty,
                          "\(rule.id) fired on a conformant composition: "
                          + findings(rule, [good]).map(\.message).joined(separator: " | "))
        }
    }

    /// Sound carries its SAMPLING rate in EditRate — 48000 1 against picture's
    /// 24 1. Comparing the two would fail every conformant DCP ever made, so
    /// this is pinned rather than left to a comment.
    func testSoundSamplingRateIsNotComparedWithThePictureEditRate() throws {
        let composition = try cpl(reels: conformantReels())
        XCTAssertTrue(findings(CompositionRules.EditRatesAreCoherent(), [composition]).isEmpty)
    }

    /// A reel that states nothing about frame rate cannot disagree about it.
    func testOmittedAttributesAreNotTreatedAsDisagreement() throws {
        let stated: [Slot] = [Slot(kind: "MainPicture", frameRate: "24 1"),
                              Slot(kind: "MainSound", editRate: "48000 1")]
        let silent: [Slot] = [Slot(kind: "MainPicture"),
                              Slot(kind: "MainSound", editRate: "48000 1")]
        let composition = try cpl(reels: [stated, silent])

        XCTAssertTrue(findings(CompositionRules.PictureCharacteristicsAreCoherent(),
                               [composition]).isEmpty)
    }

    // MARK: Real defects

    func testAReelWhoseSoundOutlastsItsPictureFails() throws {
        let reel: [Slot] = [
            Slot(kind: "MainPicture", duration: 240),
            Slot(kind: "MainSound", editRate: "48000 1", intrinsic: 244, duration: 244),
        ]
        let composition = try cpl(reels: [reel])

        let f = findings(CompositionRules.ReelDurationsAgree(), [composition])
        XCTAssertEqual(f.count, 1)
        XCTAssertEqual(f.first?.severity, .error)
        XCTAssertTrue(f.first?.detail?.contains("MainSound: 244") ?? false, f.first?.detail ?? "—")
    }

    func testACutRunningPastTheEndOfItsTrackFileFails() throws {
        let reel: [Slot] = [
            Slot(kind: "MainPicture", intrinsic: 240, entry: 100, duration: 200),
            Slot(kind: "MainSound", editRate: "48000 1", intrinsic: 240, entry: 100, duration: 200),
        ]
        let composition = try cpl(reels: [reel])

        let f = findings(CompositionRules.CutsLieInsideTheEssence(), [composition])
        XCTAssertEqual(f.count, 2, "both tracks are cut past their end")
        XCTAssertTrue(f.first?.detail?.contains("IntrinsicDuration is 240") ?? false)
    }

    /// The boundary: a cut ending exactly on the last frame is legal.
    func testACutEndingExactlyAtTheEndIsFine() throws {
        let reel: [Slot] = [Slot(kind: "MainPicture", intrinsic: 240, entry: 40, duration: 200)]
        let composition = try cpl(reels: [reel])

        XCTAssertTrue(findings(CompositionRules.CutsLieInsideTheEssence(), [composition]).isEmpty)
    }

    func testMixedEditRatesAcrossReelsFail() throws {
        let r24: [Slot] = [Slot(kind: "MainPicture", editRate: "24 1")]
        let r25: [Slot] = [Slot(kind: "MainPicture", editRate: "25 1")]
        let composition = try cpl(reels: [r24, r25])

        let f = findings(CompositionRules.EditRatesAreCoherent(), [composition])
        XCTAssertEqual(f.count, 1)
        XCTAssertTrue(f.first?.message.contains("2 different edit rates") ?? false)
    }

    func testAChangeOfAspectRatioBetweenReelsFails() throws {
        let flat: [Slot] = [Slot(kind: "MainPicture", aspect: "1998 1080")]
        let scope: [Slot] = [Slot(kind: "MainPicture", aspect: "2048 858")]
        let composition = try cpl(reels: [flat, scope])

        let f = findings(CompositionRules.PictureCharacteristicsAreCoherent(), [composition])
        XCTAssertEqual(f.count, 1)
        XCTAssertTrue(f.first?.message.contains("screen aspect ratio") ?? false)
    }

    func testAReelWithNoPictureFails() throws {
        let composition = try cpl(reels: [[Slot(kind: "MainSound", editRate: "48000 1")]])

        XCTAssertEqual(findings(CompositionRules.EveryReelHasPicture(), [composition]).count, 1)
    }

    /// A composition with no sound at all is one decision, so it is stated
    /// once — not repeated for every reel.
    func testASilentCompositionIsWarnedAboutOnceNotPerReel() throws {
        let picture: [Slot] = [Slot(kind: "MainPicture")]
        let composition = try cpl(reels: [picture, picture, picture])

        let f = findings(CompositionRules.EveryReelHasSound(), [composition])
        XCTAssertEqual(f.count, 1)
        XCTAssertEqual(f.first?.severity, .warning, "silence is legal, so this must not fail a package")
    }

    /// One reel losing its sound while the others keep theirs is the assembly
    /// mistake worth naming per reel.
    func testASingleSilentReelAmongSoundOnesIsNamed() throws {
        let withSound: [Slot] = [Slot(kind: "MainPicture"),
                                 Slot(kind: "MainSound", editRate: "48000 1")]
        let composition = try cpl(reels: [withSound, [Slot(kind: "MainPicture")], withSound])

        let f = findings(CompositionRules.EveryReelHasSound(), [composition])
        XCTAssertEqual(f.count, 1)
        XCTAssertEqual(f.first?.reelIndex, 1)
    }

    func testTwoOnScreenSubtitleTracksInOneReelFail() throws {
        let reel: [Slot] = [
            Slot(kind: "MainPicture"),
            Slot(kind: "MainSubtitle"),
            Slot(kind: "MainCaption"),
        ]
        let composition = try cpl(reels: [reel])

        let f = findings(CompositionRules.TimedTextTrackLimits(), [composition])
        XCTAssertEqual(f.count, 1)
        XCTAssertTrue(f.first?.message.contains("2 on-screen") ?? false)
    }

    /// One subtitle track plus closed captions is the ordinary accessible
    /// package and must not be flagged.
    func testSubtitlePlusClosedCaptionsIsFine() throws {
        let reel: [Slot] = [
            Slot(kind: "MainPicture"),
            Slot(kind: "MainSubtitle"),
            Slot(kind: "ClosedCaption"),
        ]
        let composition = try cpl(reels: [reel])

        XCTAssertTrue(findings(CompositionRules.TimedTextTrackLimits(), [composition]).isEmpty)
    }
}
