import XCTest
@testable import AlphaDCPValidation

/// IssueDate form. Two real rejections bracket this rule and they disagree:
/// a lab bounced a package for a non-UTC offset (`+02:00`), and a cinema
/// server bounced our subtitle XML for the `Z` designator. So a non-zero
/// offset is a `.warning`, `Z` is an `.info`, and `+00:00` — UTC in value,
/// numeric in spelling — is the clean form that answers both. The naive
/// designator-less form stays silent: some validators *require* exactly it,
/// so flagging it would whipsaw the operator between contradictory tools.
final class IssueDateRuleTests: XCTestCase {

    // MARK: Building a context from real XML

    private func write(_ xml: String, _ name: String) throws -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("\(name)-\(UUID().uuidString).xml")
        try xml.write(to: url, atomically: true, encoding: .utf8)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func cpl(issueDate: String) throws -> ParsedCPL {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <CompositionPlaylist xmlns="http://www.smpte-ra.org/schemas/429-7/2006/CPL">
          <Id>urn:uuid:\(UUID().uuidString.lowercased())</Id>
          <ContentTitleText>IssueDate test</ContentTitleText>
          <ContentKind>feature</ContentKind>
          <IssueDate>\(issueDate)</IssueDate>
          <ReelList>
            <Reel><Id>urn:uuid:\(UUID().uuidString.lowercased())</Id>
            <AssetList>
              <MainPicture><Id>urn:uuid:\(UUID().uuidString.lowercased())</Id>\
          <EditRate>24 1</EditRate><IntrinsicDuration>240</IntrinsicDuration>\
          <EntryPoint>0</EntryPoint><Duration>240</Duration></MainPicture>
            </AssetList></Reel>
          </ReelList>
        </CompositionPlaylist>
        """
        switch DCPXMLParsers.parseCPL(try write(xml, "CPL")) {
        case .success(let parsed): return parsed
        case .failure(let why): throw XCTSkip("fixture did not parse: \(why.reason)")
        }
    }

    private func pkl(issueDate: String) throws -> ParsedPKL {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <PackingList xmlns="http://www.smpte-ra.org/schemas/429-8/2007/PKL">
          <Id>urn:uuid:\(UUID().uuidString.lowercased())</Id>
          <IssueDate>\(issueDate)</IssueDate>
          <Issuer>t</Issuer><Creator>t</Creator>
          <AssetList/>
        </PackingList>
        """
        switch DCPXMLParsers.parsePKL(try write(xml, "PKL")) {
        case .success(let parsed): return parsed
        case .failure(let why): throw XCTSkip("fixture did not parse: \(why.reason)")
        }
    }

    private func assetMap(issueDate: String) throws -> ParsedAssetMap {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <AssetMap xmlns="http://www.smpte-ra.org/schemas/429-9/2007/AM">
          <Id>urn:uuid:\(UUID().uuidString.lowercased())</Id>
          <Creator>t</Creator>
          <VolumeCount>1</VolumeCount>
          <IssueDate>\(issueDate)</IssueDate>
          <Issuer>t</Issuer>
          <AssetList/>
        </AssetMap>
        """
        switch DCPXMLParsers.parseAssetMap(try write(xml, "ASSETMAP")) {
        case .success(let parsed): return parsed
        case .failure(let why): throw XCTSkip("fixture did not parse: \(why.reason)")
        }
    }

    private func context(assetMap: ParsedAssetMap? = nil,
                         pkls: [ParsedPKL] = [],
                         cpls: [ParsedCPL] = [],
                         facts: [PackageContext.TimedTextFact] = []) -> PackageContext {
        let root = URL(fileURLWithPath: "/tmp/not-a-real-package")
        let pkg = DiscoveredPackage(rootURL: root,
                                    assetMapURL: root.appendingPathComponent("ASSETMAP"),
                                    pklURLs: pkls.map(\.url), cplURLs: cpls.map(\.url))
        return PackageContext(package: pkg, assetMap: assetMap, pkls: pkls,
                              cpls: cpls, timedTextFacts: facts)
    }

    private func findings(_ ctx: PackageContext) -> [Finding] {
        let rule = StructureRules.IssueDatesAreUTC()
        guard rule.applies(to: ctx) else { return [] }
        return rule.check(ctx)
    }

    // MARK: The forms that pass

    /// The form AlphaSUB and AlphaDCP write: UTC in value, numeric in
    /// spelling. Clean on every carrier — if this ever regresses, the product
    /// starts flagging its own output.
    func testPlusZeroZeroIsClean() throws {
        let ctx = context(assetMap: try assetMap(issueDate: "2026-08-10T12:00:00+00:00"),
                          pkls: [try pkl(issueDate: "2026-08-10T12:00:00+00:00")],
                          cpls: [try cpl(issueDate: "2026-08-10T12:00:00+00:00")],
                          facts: [.init(assetID: UUID(), relativePath: "sub.mxf",
                                        issueDate: "2026-08-04T14:39:20+00:00")])
        XCTAssertTrue(findings(ctx).isEmpty)
    }

    /// A negative zero offset is the same instant, and equally clean.
    func testMinusZeroZeroIsClean() throws {
        let f = findings(context(cpls: [try cpl(issueDate: "2026-08-10T12:00:00-00:00")]))
        XCTAssertTrue(f.isEmpty)
    }

    /// The naive form carries no zone at all; some validators require exactly
    /// this, so the rule must not touch it.
    func testTheNaiveFormPasses() throws {
        let ctx = context(cpls: [try cpl(issueDate: "2026-08-10T12:00:00")])
        XCTAssertTrue(findings(ctx).isEmpty)
    }

    // MARK: The offset form

    func testANumericOffsetOnTheCPLIsFlagged() throws {
        let composition = try cpl(issueDate: "2026-08-04T16:41:34+02:00")
        let f = findings(context(cpls: [composition]))
        XCTAssertEqual(f.count, 1)
        XCTAssertEqual(f.first?.severity, .warning)
        XCTAssertTrue(f.first?.message.contains("+02:00") ?? false)
        XCTAssertEqual(f.first?.assetPath, composition.url.lastPathComponent)
        XCTAssertEqual(f.first?.cplID, composition.id)
    }

    /// The advice must not send the operator back to the spelling a server
    /// already rejected.
    func testTheOffsetAdviceRecommendsTheNumericZeroZone() throws {
        let f = findings(context(cpls: [try cpl(issueDate: "2026-08-04T16:41:34+02:00")]))
        let detail = try XCTUnwrap(f.first?.detail)
        XCTAssertTrue(detail.contains("+00:00"))
        XCTAssertFalse(detail.contains("20Z"), "must no longer suggest the Z designator")
    }

    // MARK: The Z designator

    /// `Z` is legal and everywhere, so it is reported for the record only —
    /// a warning here would drown the report on third-party packages.
    func testTheZDesignatorIsReportedAsInfo() throws {
        let f = findings(context(cpls: [try cpl(issueDate: "2026-08-10T12:00:00Z")]))
        XCTAssertEqual(f.count, 1)
        XCTAssertEqual(f.first?.severity, .info)
        XCTAssertTrue(f.first?.detail?.contains("2026-08-10T12:00:00+00:00") ?? false,
                      "the suggestion must be the same instant, respelled")
    }

    func testEveryCarrierIsInspected() throws {
        let ctx = context(assetMap: try assetMap(issueDate: "2026-08-10T12:00:00+01:00"),
                          pkls: [try pkl(issueDate: "2026-08-10T12:00:00+01:00")],
                          cpls: [try cpl(issueDate: "2026-08-10T12:00:00+01:00")])
        XCTAssertEqual(findings(ctx).count, 3, "ASSETMAP, PKL and CPL must each be named")
    }

    /// The lab's original complaint: the offset inside the wrapped subtitle
    /// XML, invisible in every XML file of the package.
    func testAWrappedSubtitleIssueDateWithAnOffsetIsFlagged() throws {
        let ctx = context(facts: [.init(assetID: UUID(), relativePath: "film_sub.mxf",
                                        issueDate: "2026-06-06T14:00:00+02:00")])
        let f = findings(ctx)
        XCTAssertEqual(f.count, 1)
        XCTAssertEqual(f.first?.assetPath, "film_sub.mxf")
        XCTAssertTrue(f.first?.message.contains("subtitle") ?? false)
    }

    // MARK: End to end, through a real 429-5 MXF

    /// A minimal but genuine KLV stream: a filler partition, then the 428-7
    /// document as one clip-wrapped essence value — the shape MXFKLVReader
    /// walks in a real timed-text MXF.
    private func timedTextMXF(issueDate: String) -> Data {
        func klv(_ keyTail: [UInt8], _ value: Data) -> Data {
            var d = Data([0x06, 0x0E, 0x2B, 0x34] + keyTail)
            d.append(0x84)  // BER long form, 4-byte length
            var n = UInt32(value.count).bigEndian
            d.append(Data(bytes: &n, count: 4))
            d.append(value)
            return d
        }
        let header = klv([0x02, 0x05, 0x01, 0x01, 0x0D, 0x01,
                          0x02, 0x01, 0x01, 0x02, 0x04, 0x00],
                         Data(repeating: 0, count: 88))
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <SubtitleReel xmlns="http://www.smpte-ra.org/schemas/428-7/2014/DCST">
        <Id>urn:uuid:\(UUID().uuidString.lowercased())</Id>
        <ContentTitleText>t</ContentTitleText>
        <IssueDate>\(issueDate)</IssueDate>
        <ReelNumber>1</ReelNumber>
        <Language>en</Language>
        <EditRate>24 1</EditRate>
        <TimeCodeRate>24</TimeCodeRate>
        <StartTime>00:00:00:00</StartTime>
        <SubtitleList/>
        </SubtitleReel>
        """
        let essence = klv([0x01, 0x02, 0x10, 0x00, 0x0D, 0x01,
                           0x03, 0x01, 0x17, 0x01, 0x01, 0x01],
                          Data(xml.utf8))
        return header + essence
    }

    private func packageWithSubtitleMXF(issueDate: String, in tmp: TempDir) throws -> SyntheticPackage {
        try SyntheticPackage.make(in: tmp.url) {
            $0.tracks = [
                ("picture", "MainPicture", Data(repeating: 0xA1, count: 4096)),
                ("sound", "MainSound", Data(repeating: 0xB2, count: 2048)),
                ("subtitle", "MainSubtitle", timedTextMXF(issueDate: issueDate)),
            ]
        }
    }

    func testAnOffsetInsideTheWrappedSubtitleMXFIsFoundOnDisk() throws {
        let tmp = TempDir()
        let pkg = try packageWithSubtitleMXF(issueDate: "2026-08-04T16:41:34+02:00", in: tmp)

        let report = ValidationEngine.validate(packageURL: pkg.root)

        let f = try XCTUnwrap(report.warnings.first { $0.ruleID == "ST429-ISSUE-DATE-UTC" })
        XCTAssertEqual(f.assetPath, try XCTUnwrap(pkg.fileNames["subtitle"]))
        XCTAssertTrue(f.message.contains("+02:00"))
    }

    /// The quick preset reads no essence byte: the XML-file dates are still
    /// checked, the wrapped one is not.
    func testQuickValidationDoesNotUnwrapTheSubtitleMXF() throws {
        let tmp = TempDir()
        let pkg = try packageWithSubtitleMXF(issueDate: "2026-08-04T16:41:34+02:00", in: tmp)

        let report = ValidationEngine.validate(packageURL: pkg.root, options: .quick)

        XCTAssertFalse(report.findings.contains { $0.ruleID == "ST429-ISSUE-DATE-UTC" })
    }

    /// A UTC wrapped document is the conformant case end to end.
    func testAUTCWrappedSubtitlePassesOnDisk() throws {
        let tmp = TempDir()
        let pkg = try packageWithSubtitleMXF(issueDate: "2026-08-04T14:39:20+00:00", in: tmp)

        let report = ValidationEngine.validate(packageURL: pkg.root)

        XCTAssertFalse(report.findings.contains { $0.ruleID == "ST429-ISSUE-DATE-UTC" })
    }
}
