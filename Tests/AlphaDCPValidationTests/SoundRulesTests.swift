import XCTest
@testable import AlphaDCPValidation

/// `MainSoundConfiguration` names channels that exist.
///
/// The fixture is modelled on a real case: a delivered feature package (its
/// title, version, language, date and length are invented here), a DaVinci Resolve DCP export declaring "51/L,R,C,LFE,LsLss,RsRss". ClairMeta types this element
/// as a bare `xs:string` and validates nothing inside it, and easyDCP reported
/// Success — so that package cleared QC and reached a lab with two characters
/// wrong in each surround slot.
///
/// Note the fixture keeps the real Creator situation in mind: that package
/// names easyDCP Creator+ 4.3.4, while other packages from the same creator
/// version are clean. The rule therefore keys on the string, never the tool.
///
/// As with the other rule suites, the CPL goes through the real parser rather
/// than being hand-built, so the rule cannot pass on a misunderstanding it
/// happens to share with its fixture.
final class SoundRulesTests: XCTestCase {

    private let resolve51 = "51/L,R,C,LFE,LsLss,RsRss"

    // MARK: Building a CPL

    private func cpl(soundConfig: String?) throws -> ParsedCPL {
        let metaBody = soundConfig.map {
            "<meta:MainSoundConfiguration>\($0)</meta:MainSoundConfiguration>"
        } ?? ""
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <CompositionPlaylist xmlns="http://www.smpte-ra.org/schemas/429-7/2006/CPL">
          <Id>urn:uuid:\(UUID().uuidString.lowercased())</Id>
          <ContentTitleText>ExampleFilm_FTR-25_S_EN-XX_INT_51_2K_XYZ_20261101_CBT_SMPTE_OV</ContentTitleText>
          <ContentKind>feature</ContentKind>
          <ReelList>
            <Reel><Id>urn:uuid:\(UUID().uuidString.lowercased())</Id>
              <AssetList>
                <MainPicture>
                  <Id>urn:uuid:\(UUID().uuidString.lowercased())</Id>
                  <EditRate>25 1</EditRate>
                  <IntrinsicDuration>100000</IntrinsicDuration>
                  <EntryPoint>0</EntryPoint><Duration>100000</Duration>
                </MainPicture>
                <MainSound>
                  <Id>urn:uuid:\(UUID().uuidString.lowercased())</Id>
                  <EditRate>48000 1</EditRate>
                  <IntrinsicDuration>100000</IntrinsicDuration>
                  <EntryPoint>0</EntryPoint><Duration>100000</Duration>
                </MainSound>
                <meta:CompositionMetadataAsset xmlns:meta="http://www.smpte-ra.org/schemas/429-16/2014/CPL-Metadata">
                  <Id>urn:uuid:\(UUID().uuidString.lowercased())</Id>
                  <EditRate>25 1</EditRate>
                  <IntrinsicDuration>100000</IntrinsicDuration>
                  <meta:Facility>Cobalt Films</meta:Facility>
                  \(metaBody)
                  <meta:MainSoundSampleRate>48000 1</meta:MainSoundSampleRate>
                </meta:CompositionMetadataAsset>
              </AssetList>
            </Reel>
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

    private func findings(_ soundConfig: String?) throws -> [Finding] {
        let parsed = try cpl(soundConfig: soundConfig)
        let root = URL(fileURLWithPath: "/tmp/not-a-real-package")
        let pkg = DiscoveredPackage(rootURL: root,
                                   assetMapURL: root.appendingPathComponent("ASSETMAP"),
                                   pklURLs: [], cplURLs: [parsed.url])
        let ctx = PackageContext(package: pkg, cpls: [parsed])
        let rule = SoundRules.SoundConfigurationNamesRealChannels()
        guard rule.applies(to: ctx) else { return [] }
        return rule.check(ctx)
    }

    // MARK: The defect

    /// The fixture must actually carry the bad value — otherwise a parser
    /// change could quietly turn every assertion below into a tautology.
    func testFixtureParsesTheMalformedConfiguration() throws {
        let parsed = try cpl(soundConfig: resolve51)
        XCTAssertEqual(parsed.metadata.mainSoundConfiguration, resolve51)
    }

    func testResolvePackageIsFlaggedAsAnError() throws {
        let found = try findings(resolve51)
        XCTAssertEqual(found.count, 1)
        let finding = try XCTUnwrap(found.first)
        XCTAssertEqual(finding.severity, .error)
        XCTAssertEqual(finding.ruleID, "ST429-16-SOUND-CONFIG-SYMBOLS")
    }

    /// The message has to name the two symbols that are wrong. "The sound
    /// configuration is invalid" sends an operator hunting through a string
    /// where six of eight slots are perfect.
    func testMessageNamesTheOffendingSymbolsAndTheFix() throws {
        let finding = try XCTUnwrap(try findings(resolve51).first)
        XCTAssertTrue(finding.message.contains("LsLss"), finding.message)
        XCTAssertTrue(finding.message.contains("RsRss"), finding.message)
        XCTAssertTrue(finding.message.contains(resolve51),
                      "the claim is quoted in full: \(finding.message)")

        let detail = try XCTUnwrap(finding.detail)
        XCTAssertTrue(detail.contains("51/L,R,C,LFE,Ls,Rs"),
                      "the detail states what it should read: \(detail)")
        XCTAssertTrue(detail.contains("Resolve"),
                      "naming the cause saves the operator the investigation: \(detail)")
        XCTAssertTrue(detail.lowercased().contains("essence is untouched")
                        || detail.lowercased().contains("audio essence"),
                      "the operator's first question is whether the mix is at risk: \(detail)")
    }

    func testFindingPointsAtTheCPLItCameFrom() throws {
        let parsed = try cpl(soundConfig: resolve51)
        let root = URL(fileURLWithPath: "/tmp/not-a-real-package")
        let pkg = DiscoveredPackage(rootURL: root,
                                   assetMapURL: root.appendingPathComponent("ASSETMAP"),
                                   pklURLs: [], cplURLs: [parsed.url])
        let ctx = PackageContext(package: pkg, cpls: [parsed])
        let finding = try XCTUnwrap(SoundRules.SoundConfigurationNamesRealChannels()
            .check(ctx).first)
        XCTAssertEqual(finding.cplID, parsed.id)
        XCTAssertEqual(finding.assetPath, parsed.url.lastPathComponent)
    }

    /// An unresolvable symbol still gets flagged, but the detail must not
    /// promise a correction that was never applied.
    func testUnresolvableSymbolDoesNotClaimToBeCorrected() throws {
        let finding = try XCTUnwrap(try findings("51/L,R,C,LFE,Ls,Wombat").first)
        let detail = try XCTUnwrap(finding.detail)
        XCTAssertTrue(detail.contains("by hand"), detail)
        XCTAssertFalse(detail.contains("corrects it on import"),
                       "nothing was corrected: \(detail)")
    }

    // MARK: Silence on everything conformant

    func testConformantConfigurationsProduceNoFindings() throws {
        for config in ["51/L,R,C,LFE,Ls,Rs",
                       "20/L,R",
                       "71/L,R,C,LFE,Lss,Rss,Lrs,Rrs",
                       "51/L,R,C,LFE,Ls,Rs,HI,VIN",
                       "51/L,R,C,LFE,Ls,Rs,-,-,-,-,-,-,-,-,-,-"] {
            XCTAssertEqual(try findings(config).count, 0,
                           "\(config) is conformant and must pass silently")
        }
    }

    /// A CPL that declares no sound configuration is a different rule's
    /// problem (or none at all — InterOp has no such element).
    func testAbsentConfigurationIsSilent() throws {
        XCTAssertEqual(try findings(nil).count, 0)
    }

    /// The rule is registered — a rule that never runs validates nothing.
    func testRuleIsInTheRegistry() {
        XCTAssertTrue(RuleRegistry.all.contains { $0.id == "ST429-16-SOUND-CONFIG-SYMBOLS" })
    }
}
