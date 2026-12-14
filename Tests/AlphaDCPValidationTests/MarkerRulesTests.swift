import XCTest
@testable import AlphaDCPValidation

/// Marker-track coherence: offsets that must lie on their own virtual track,
/// and a track whose virtual duration must be the reel's.
///
/// The reference defect is the easyDCP signature a lab rejected: reel of N
/// frames, LFOC correctly placed at N−1, but the MainMarkers asset's
/// IntrinsicDuration written as N−1 too — the LFOC offset instead of the reel
/// duration — leaving LFOC one frame past the end of its own track.
final class MarkerRulesTests: XCTestCase {

    struct MarkerTrack {
        var intrinsic: Int? = nil
        var duration: Int? = nil
        var markers: [(label: String, offset: Int)] = []
    }

    private func cpl(reelDuration: Int, markers track: MarkerTrack?) throws -> ParsedCPL {
        var markerXML = ""
        if let track {
            var body = "<Id>urn:uuid:\(UUID().uuidString.lowercased())</Id>"
            body += "<EditRate>24 1</EditRate>"
            if let v = track.intrinsic { body += "<IntrinsicDuration>\(v)</IntrinsicDuration>" }
            if let v = track.duration { body += "<Duration>\(v)</Duration>" }
            if !track.markers.isEmpty {
                body += "<MarkerList>" + track.markers.map {
                    "<Marker><Label>\($0.label)</Label><Offset>\($0.offset)</Offset></Marker>"
                }.joined() + "</MarkerList>"
            }
            markerXML = "<MainMarkers>\(body)</MainMarkers>"
        }
        let picture = """
        <MainPicture><Id>urn:uuid:\(UUID().uuidString.lowercased())</Id>\
        <EditRate>24 1</EditRate><IntrinsicDuration>\(reelDuration)</IntrinsicDuration>\
        <EntryPoint>0</EntryPoint><Duration>\(reelDuration)</Duration></MainPicture>
        """
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <CompositionPlaylist xmlns="http://www.smpte-ra.org/schemas/429-7/2006/CPL">
          <Id>urn:uuid:\(UUID().uuidString.lowercased())</Id>
          <ContentTitleText>Marker test</ContentTitleText>
          <ContentKind>feature</ContentKind>
          <ReelList>
            <Reel><Id>urn:uuid:\(UUID().uuidString.lowercased())</Id>
            <AssetList>\(markerXML)\(picture)</AssetList></Reel>
          </ReelList>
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

    private func context(_ cpl: ParsedCPL) -> PackageContext {
        let root = URL(fileURLWithPath: "/tmp/not-a-real-package")
        let pkg = DiscoveredPackage(rootURL: root,
                                    assetMapURL: root.appendingPathComponent("ASSETMAP"),
                                    pklURLs: [], cplURLs: [cpl.url])
        return PackageContext(package: pkg, cpls: [cpl])
    }

    private func findings(_ rule: ValidationRule, _ cpl: ParsedCPL) -> [Finding] {
        let ctx = context(cpl)
        guard rule.applies(to: ctx) else { return [] }
        return rule.check(ctx)
    }

    // MARK: Silence on conformant input

    /// A marker track as our own writer emits it: IntrinsicDuration and
    /// Duration equal to the reel, LFOC on the last frame.
    func testAConformantMarkerTrackProducesNothing() throws {
        let good = try cpl(reelDuration: 240, markers: MarkerTrack(
            intrinsic: 240, duration: 240,
            markers: [("FFOC", 1), ("FFEC", 200), ("FFMC", 210), ("LFOC", 239)]))
        for rule in MarkerRules.all {
            XCTAssertTrue(findings(rule, good).isEmpty,
                          "\(rule.id) fired on a conformant marker track")
        }
    }

    /// The Duration element is optional — easyDCP omits it — and omitting it
    /// is not a defect when IntrinsicDuration is right.
    func testAMarkerTrackWithoutDurationIsFine() throws {
        let composition = try cpl(reelDuration: 240, markers: MarkerTrack(
            intrinsic: 240, markers: [("FFOC", 1), ("LFOC", 239)]))
        for rule in MarkerRules.all {
            XCTAssertTrue(findings(rule, composition).isEmpty,
                          "\(rule.id) fired on a duration-less marker track")
        }
    }

    /// A reel whose marker track states no IntrinsicDuration has no range to
    /// judge — the schema owns that finding, these rules stay silent.
    func testAMissingIntrinsicDurationIsNotReportedTwice() throws {
        let composition = try cpl(reelDuration: 240, markers: MarkerTrack(
            markers: [("LFOC", 239)]))
        for rule in MarkerRules.all {
            XCTAssertTrue(findings(rule, composition).isEmpty,
                          "\(rule.id) fired with no IntrinsicDuration stated")
        }
    }

    func testNoMarkerTrackMeansTheRulesDoNotApply() throws {
        let composition = try cpl(reelDuration: 240, markers: nil)
        let ctx = context(composition)
        for rule in MarkerRules.all {
            XCTAssertFalse(rule.applies(to: ctx), "\(rule.id) applied to a markerless reel")
        }
    }

    // MARK: The easyDCP signature

    /// Reel of 240, LFOC correctly at 239, but IntrinsicDuration written as
    /// 239: the lab-rejected package. The in-range rule must name LFOC; the
    /// span rule must call the track short.
    func testTheLFOCAsDurationBugFails() throws {
        let composition = try cpl(reelDuration: 240, markers: MarkerTrack(
            intrinsic: 239, markers: [("FFOC", 1), ("LFOC", 239)]))

        let range = findings(MarkerRules.MarkerOffsetsInsideTrack(), composition)
        XCTAssertEqual(range.count, 1)
        XCTAssertEqual(range.first?.severity, .error)
        XCTAssertTrue(range.first?.message.contains("LFOC") ?? false)
        XCTAssertTrue(range.first?.detail?.contains("0…238") ?? false,
                      range.first?.detail ?? "—")

        let span = findings(MarkerRules.MarkerTrackSpansReel(), composition)
        XCTAssertEqual(span.count, 1)
        XCTAssertEqual(span.first?.severity, .error)
        XCTAssertTrue(span.first?.message.contains("shorter") ?? false)
    }

    /// The same track with LFOC moved one frame earlier is still incoherent
    /// (the track ends before the reel) but no marker falls out — exactly one
    /// span error, no range error.
    func testAShortTrackWithoutAnOutOfRangeMarkerIsOneFinding() throws {
        let composition = try cpl(reelDuration: 240, markers: MarkerTrack(
            intrinsic: 239, markers: [("FFOC", 1), ("LFOC", 238)]))

        XCTAssertTrue(findings(MarkerRules.MarkerOffsetsInsideTrack(), composition).isEmpty)
        let span = findings(MarkerRules.MarkerTrackSpansReel(), composition)
        XCTAssertEqual(span.count, 1)
        XCTAssertEqual(span.first?.severity, .error)
    }

    // MARK: Lesser mismatches

    /// A marker track longer than the reel is harmless — a warning, never a
    /// failure.
    func testALongerMarkerTrackOnlyWarns() throws {
        let composition = try cpl(reelDuration: 240, markers: MarkerTrack(
            intrinsic: 241, markers: [("LFOC", 239)]))
        let span = findings(MarkerRules.MarkerTrackSpansReel(), composition)
        XCTAssertEqual(span.count, 1)
        XCTAssertEqual(span.first?.severity, .warning)
        XCTAssertTrue(findings(MarkerRules.MarkerOffsetsInsideTrack(), composition).isEmpty)
    }

    /// A stated Duration that disagrees with the reel: an RDD 52 §8.2 error
    /// on a Bv2.1 package, a warning anywhere else. This fixture declares no
    /// profile, so warning is the pinned behaviour.
    func testADurationMismatchWarnsOutsideBv21() throws {
        let composition = try cpl(reelDuration: 240, markers: MarkerTrack(
            intrinsic: 240, duration: 239, markers: [("LFOC", 239)]))
        let span = findings(MarkerRules.MarkerTrackSpansReel(), composition)
        XCTAssertEqual(span.count, 1)
        XCTAssertEqual(span.first?.severity, .warning)
        XCTAssertTrue(span.first?.message.contains("Duration") ?? false)
    }
}
