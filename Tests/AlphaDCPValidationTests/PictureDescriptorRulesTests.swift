import XCTest
@testable import AlphaDCPValidation
import AlphaSubDCPRead

/// The picture MXF header checks against asdcp-info output. The base dump is
/// the shape asdcp-info prints for a real 2K SMPTE picture track file (a
/// feature's reel, trimmed to the sets the rules read); each test changes one
/// line, so it states exactly which property is wrong.
final class PictureDescriptorRulesTests: XCTestCase {

    static let base = """
    SMPTE 429 file essence type is JPEG 2000 pictures, (2300 edit units).
    060e2b34.02050101.0d010201.01020400  len:     120 (ClosedCompleteHeader)
      MajorVersion       = 1
      OperationalPattern = 060e2b34.04010102.0d010201.10000000
    Essence Containers:
      060e2b34.04010103.0d010301.027f0100
      060e2b34.04010107.0d010301.020c0100
    060e2b34.02050101.0d010201.01050100  len:    1628 (Primer)
    Primer: 90 entries
      02 01: 060e2b34.01010102.04070100.00000000 StructuralComponent_DataDefinition

    060e2b34.02530101.0d010101.01012f00  len:     206 (Preface)
                 InstanceUID = d01fd465-6dc5-4dc6-b6b6-b82e36afec93
          OperationalPattern = 060e2b34.04010102.0d010201.10000000
           EssenceContainers:
      060e2b34.04010103.0d010301.027f0100
      060e2b34.04010107.0d010301.020c0100
                   DMSchemes:

    060e2b34.02530101.0d010101.01013b00  len:     112 (Track)
                     TrackID = 2
                    EditRate = 24/1

    060e2b34.02530101.0d010101.01012900  len:     249 (RGBAEssenceDescriptor)
                 InstanceUID = 0e0ac1c5-4721-4a0e-ad0c-3bd85df8bdb9
              SubDescriptors:
      5a6dda22-6806-49e2-a5a5-9b4a7fab4b43
               LinkedTrackID = 2
                  SampleRate = 24/1
           ContainerDuration = 2300
            EssenceContainer = 060e2b34.04010107.0d010301.020c0100
                 FrameLayout = 0
                 StoredWidth = 1998
                StoredHeight = 1080
                 AspectRatio = 1998/1080
        PictureEssenceCoding = 060e2b34.04010109.04010202.03010103
             ComponentMaxRef = 4095
             ComponentMinRef = 0
                 PixelLayout =

    060e2b34.02530101.0d010101.01015a00  len:     174 (JPEG2000PictureSubDescriptor)
                 InstanceUID = 5a6dda22-6806-49e2-a5a5-9b4a7fab4b43
                       Rsize = 3
                       Xsize = 1998
                       Ysize = 1080
                      XOsize = 0
                      YOsize = 0
                      XTsize = 1998
                      YTsize = 1080
                     XTOsize = 0
                     YTOsize = 0
                       Csize = 3
           AspectRatio: 1998/1080
              EditRate: 24/1
            SampleRate: 24/1
           StoredWidth: 1998
                 Rsize: 3
    """

    static let goodKey: [UInt8] = [0x06, 0x0E, 0x2B, 0x34, 0x01, 0x02, 0x01, 0x01,
                                   0x0D, 0x01, 0x03, 0x01, 0x15, 0x01, 0x08, 0x01]

    typealias R = PictureDescriptorRules

    /// The base dump with `key = old` lines set to `value` (nil removes them).
    func dump(_ edits: [String: String?] = [:], firstLine: String? = nil) -> String {
        var lines = Self.base.components(separatedBy: "\n")
        if let firstLine { lines[0] = firstLine }
        for (key, value) in edits {
            lines = lines.compactMap { line in
                let t = line.trimmingCharacters(in: .whitespaces)
                // Both notations: the header's `Key = v` and the -d summary's `Key: v`.
                if t.hasPrefix(key + ":") { return value.map { "    \(key): \($0)" } }
                guard t.hasPrefix(key + " "), t.contains(" = ") else { return line }
                guard let value else { return nil }
                return "    \(key) = \(value)"
            }
        }
        return lines.joined(separator: "\n")
    }

    func fact(_ text: String, key: [UInt8]? = goodKey, stereoCPL: Bool = false) -> R.Fact {
        R.Fact(assetID: UUID(), relativePath: "pic.mxf", cplStereoscopic: stereoCPL,
               dump: MXFHeaderDump.parse(text), essenceElementKey: key)
    }

    /// Every finding the header rules would raise, as (rule, severity, message).
    func run(_ f: R.Fact) -> [(String, Severity, String)] {
        let checks: [(String, @Sendable (R.Fact) -> [R.Issue])] = [
            ("OP", R.operationalPattern), ("CONTAINER", R.container), ("WRAP", R.wrapping),
            ("CODING", R.coding), ("RSIZ", R.rsiz), ("SIZE", R.sizes), ("PRESENT", R.present),
            ("ORIGIN", R.origin), ("CSIZ", R.csiz), ("LAYOUT", R.layout), ("RANGE", R.range),
            ("RATE", R.sampleRate), ("EDIT", R.editRate), ("FORMAT", R.format), ("FILL", R.fill),
            ("EEKEY", R.elementKey),
        ]
        return checks.flatMap { name, c in c(f).map { (name, $0.severity, $0.message) } }
    }

    func rules(_ f: R.Fact) -> [String] { run(f).map(\.0) }

    // MARK: Parsing

    func testParsesTheDumpBySet() {
        let d = MXFHeaderDump.parse(Self.base)
        XCTAssertEqual(d.partitionPacks.count, 1)
        XCTAssertEqual(d.pictureDescriptor?.name, "RGBAEssenceDescriptor")
        XCTAssertEqual(d.pictureDescriptor?.fields["EssenceContainer"], "060e2b34.04010107.0d010301.020c0100")
        XCTAssertEqual(d.preface?.lists["EssenceContainers"]?.count, 2)
        XCTAssertEqual(d.partitionPacks.first?.lists["EssenceContainers"]?.count, 2)
        XCTAssertEqual(d.int(d.jpeg2000SubDescriptor, "Rsize"), 3)
        XCTAssertEqual(d.editRate, MXFHeaderDump.Rational(24, 1))
        XCTAssertEqual(d.summary["StoredWidth"], "1998")
        // Primer lines are not properties of anything.
        XCTAssertNil(d.sets(named: "Primer").first?.fields["02 01"])
    }

    func testAConformantHeaderPasses() {
        XCTAssertTrue(run(fact(dump())).isEmpty, "\(run(fact(dump())))")
    }

    // MARK: Operational pattern, container, wrapping (ST 429-3 §6.2, §7; ST 429-4 §7.1, Table 2; ST 422)

    func testInteropOPAtomPasses() {
        XCTAssertFalse(rules(fact(dump(["OperationalPattern": "060e2b34.04010101.0d010201.10000000"]))).contains("OP"))
    }

    func testOP1aIsNamed() {
        let r = run(fact(dump(["OperationalPattern": "060e2b34.04010101.0d010201.01010100"])))
        let op = r.filter { $0.0 == "OP" }
        XCTAssertEqual(op.count, 1, "one finding per file, however many places carry the label")
        XCTAssertEqual(op.first?.1, .error)
        XCTAssertTrue(op.first?.2.contains("OP1a") == true)
    }

    func testOPAtomWithANonZeroTailFails() {
        XCTAssertTrue(rules(fact(dump(["OperationalPattern": "060e2b34.04010102.0d010201.10000100"]))).contains("OP"))
    }

    func testP1PassesContainerButFailsWrap() {
        let r = rules(fact(dump(["EssenceContainer": "060e2b34.04010107.0d010301.020c0600"])))
        XCTAssertFalse(r.contains("CONTAINER"))
        XCTAssertTrue(run(fact(dump(["EssenceContainer": "060e2b34.04010107.0d010301.020c0600"])))
            .contains { $0.0 == "WRAP" && $0.2.contains("P1") })
    }

    func testClipWrappedFailsWrap() {
        // ST 429-4 §7.1 requires frame wrapping, and Table 2 names the
        // frame-wrapped JPEG 2000 container; the rule also accepts the P1
        // label, as a common commercial validator does. A clip-wrapped label
        // is neither, so it fails both the container and the wrapping check.
        let r = run(fact(dump(["EssenceContainer": "060e2b34.04010107.0d010301.020c0200"])))
        XCTAssertTrue(r.contains { $0.0 == "CONTAINER" })
        XCTAssertTrue(r.contains { $0.0 == "WRAP" && $0.2.contains("clip-wrapped") })
    }

    func testANonPictureContainerFailsOnceNotTwice() {
        let r = rules(fact(dump(["EssenceContainer": "060e2b34.04010101.0d010301.02060100"])))
        XCTAssertTrue(r.contains("CONTAINER"))
        XCTAssertFalse(r.contains("WRAP"))
    }

    func testMissingContainerLabel() {
        let r = run(fact(dump(["EssenceContainer": nil])))
        XCTAssertTrue(r.contains { $0.0 == "CONTAINER" && $0.2.contains("no essence container label") })
    }

    func testFileNotASDCPIsJudgedFromThePartitionPack() {
        // asdcp-info's output for an OP1a, clip-wrapped export: partition pack only.
        let text = """
        File is not AS-DCP: /x/pic.mxf
        060e2b34.02050101.0d010201.01020400  len:     120 (ClosedCompleteHeader)
          OperationalPattern = 060e2b34.04010101.0d010201.01010100
        Essence Containers:
          060e2b34.04010101.0d010301.020c0200
        """
        let f = fact(text, key: nil)
        let r = run(f)
        XCTAssertTrue(r.contains { $0.0 == "OP" })
        XCTAssertTrue(r.contains { $0.0 == "WRAP" && $0.2.contains("clip-wrapped") })
        XCTAssertTrue(r.contains { $0.0 == "CONTAINER" })
        XCTAssertFalse(r.contains { $0.0 == "EEKEY" }, "no essence walked and no descriptor: nothing to say")
        XCTAssertTrue(MXFHeaderDump.parse(text).notASDCP)
    }

    // MARK: Descriptor (ST 429-4 §7.3.2, §7.5, Tables 3–5)

    func testUnknownCodingSkipsTheSizeChecks() {
        let r = rules(fact(dump(["PictureEssenceCoding": "060e2b34.04010109.04010202.03010105",
                                 "Xsize": "5000"])))
        XCTAssertTrue(r.contains("CODING"))
        XCTAssertFalse(r.contains("SIZE"))
        XCTAssertFalse(r.contains("RATE"))
        XCTAssertTrue(r.contains("RSIZ"), "Rsiz 3 contradicts an unknown profile")
    }

    func testRsiz() {
        XCTAssertTrue(run(fact(dump(["Rsize": "4"]))).contains { $0.0 == "RSIZ" && $0.2.contains("says 4K") })
        XCTAssertTrue(run(fact(dump(["Rsize": "5"]))).contains { $0.0 == "RSIZ" && $0.2.contains("neither") })
        let missing = run(fact(dump(["Rsize": nil])))
        XCTAssertTrue(missing.contains { $0.0 == "PRESENT" && $0.2.contains("Rsiz") })
        XCTAssertFalse(missing.contains { $0.0 == "RSIZ" })
    }

    func testSizesAgainstTheContainer() {
        XCTAssertTrue(run(fact(dump(["Xsize": "2100"]))).contains { $0.0 == "SIZE" && $0.1 == .error })
        let tall = rules(fact(dump(["StoredHeight": "1100"])))
        XCTAssertTrue(tall.contains("SIZE"))
        XCTAssertTrue(tall.contains("FILL"))
    }

    func testOffsetsComponentsLayoutRange() {
        XCTAssertEqual(run(fact(dump(["XOsize": "8"]))).first { $0.0 == "ORIGIN" }?.1, .warning)
        XCTAssertTrue(rules(fact(dump(["Csize": "4"]))).contains("CSIZ"))
        XCTAssertTrue(rules(fact(dump(["FrameLayout": "1"]))).contains("LAYOUT"))
        XCTAssertTrue(rules(fact(dump(["ComponentMaxRef": "1023"]))).contains("RANGE"))
    }

    func testANonRGBADescriptorIsOneFinding() {
        let text = dump(["ComponentMaxRef": "1023"])
            .replacingOccurrences(of: "(RGBAEssenceDescriptor)", with: "(CDCIEssenceDescriptor)")
        let range = run(fact(text)).filter { $0.0 == "RANGE" }
        XCTAssertEqual(range.count, 1)
        XCTAssertTrue(range[0].2.contains("not an RGBA descriptor"))
    }

    func testMissingSampleRateIsAnError() {
        XCTAssertEqual(run(fact(dump(["SampleRate": nil]))).first { $0.0 == "PRESENT" }?.1, .error)
    }

    func testMissingSubDescriptorIsOneFinding() {
        let text = Self.base.components(separatedBy: "(JPEG2000PictureSubDescriptor)")[0]
            .components(separatedBy: "\n").dropLast().joined(separator: "\n")
        let present = run(fact(text)).filter { $0.0 == "PRESENT" }
        XCTAssertEqual(present.count, 1)
        XCTAssertTrue(present[0].2.contains("no JPEG 2000 sub-descriptor"))
    }

    // MARK: Rates and formats (ST 429-4 Table 4; ST 429-2 §8.3, Table 1)

    /// GitHub issue cobaltfilms/AlphaDCP#41: a SMPTE 2K package at 25 fps got
    /// a warning for a rate ST 429-2 §8.3 Table 1 allows, where a common
    /// commercial validator reports nothing. What is left is a note that DCI names 24/48 only.
    func testTwentyFiveIsAConformantRateNotAWarning() {
        let f = fact(dump(["SampleRate": "25/1", "EditRate": "25/1"]))
        let r = run(f)
        XCTAssertFalse(r.contains { $0.1 == .warning || $0.1 == .error }, "\(r)")
        XCTAssertEqual(r.map(\.0), ["RATE"])
        XCTAssertEqual(r.first?.1, .info)
        let rate = PictureDescriptorRules.sampleRate(f)
        XCTAssertTrue(rate.first?.detail?.hasPrefix("Not a defect") == true)
        XCTAssertTrue(rate.first?.detail?.contains("24, 25, 30, 48, 50, 60") == true)
    }

    func testEveryST4292RateOfA2KPictureRaisesNoWarning() {
        for fps in [24, 25, 30, 48, 50, 60] {
            let r = run(fact(dump(["SampleRate": "\(fps)/1", "EditRate": "\(fps)/1"])))
            XCTAssertFalse(r.contains { $0.1 != .info }, "\(fps) fps: \(r)")
            XCTAssertEqual(r.contains { $0.0 == "RATE" }, ![24, 48].contains(fps),
                           "\(fps) fps: only a rate DCI does not name is noted")
        }
    }

    func testTheDCINoteRuleIsInfoAndPassesThroughTheEngine() {
        let rule = PictureDescriptorRules.all.first { $0.id == "DCI-MXF-PIC-RATE" }
        XCTAssertEqual(rule?.severity, .info)
        let root = URL(fileURLWithPath: "/tmp/A_Quiet_Sea_FTR")
        var ctx = PackageContext(package: DiscoveredPackage(rootURL: root, assetMapURL: root.appendingPathComponent("ASSETMAP"),
                                                            pklURLs: [], cplURLs: []))
        ctx.pictureDescriptorFacts = [fact(dump(["SampleRate": "25/1", "EditRate": "25/1"]))]
        let report = ValidationEngine.run(ctx, rules: PictureDescriptorRules.all)
        XCTAssertEqual(report.outcomes.first { $0.rule == "DCI-MXF-PIC-RATE" }?.status, .pass)
        XCTAssertTrue(report.warnings.isEmpty, "\(report.warnings.map(\.message))")
        XCTAssertEqual(report.notes.map(\.ruleID), ["DCI-MXF-PIC-RATE"])
    }

    func testFourKAtTwentyFiveIsNotedNotWarned() {
        // ST 429-2 allows 24, 25, 30 for 4K; DCI names 24 only.
        let text = dump(["StoredWidth": "3996", "StoredHeight": "2160", "Xsize": "3996", "Ysize": "2160",
                         "XTsize": "3996", "YTsize": "2160", "Rsize": "4",
                         "PictureEssenceCoding": "060e2b34.04010109.04010202.03010104",
                         "SampleRate": "25/1", "EditRate": "25/1"])
        let r = run(fact(text))
        XCTAssertEqual(r.map(\.0), ["RATE"], "\(r)")
        XCTAssertEqual(r.first?.1, .info)
    }

    func testStereoscopicHalfEditRate() {
        let text = dump(["SampleRate": "48/1", "StoredWidth": "2048", "Xsize": "2048", "XTsize": "2048"],
                        firstLine: "SMPTE 429 file essence type is JPEG 2000 stereoscopic pictures, (2300 edit units).")
        let r = rules(fact(text))
        XCTAssertFalse(r.contains("EDIT"), "\(run(fact(text)))")
        XCTAssertFalse(r.contains("FORMAT"))
    }

    func testEditRateMismatch() {
        XCTAssertTrue(run(fact(dump(["EditRate": "25/1"]))).contains { $0.0 == "EDIT" && $0.1 == .error })
    }

    func testFourKScopeAtFortyEightIsNotAFormat() {
        let text = dump(["StoredWidth": "4096", "StoredHeight": "1716", "Xsize": "4096", "Ysize": "1716",
                         "XTsize": "4096", "YTsize": "1716", "Rsize": "4",
                         "PictureEssenceCoding": "060e2b34.04010109.04010202.03010104",
                         "SampleRate": "48/1", "EditRate": "48/1"])
        let r = run(fact(text))
        XCTAssertFalse(r.contains { $0.0 == "RATE" })
        XCTAssertTrue(r.contains { $0.0 == "FORMAT" && $0.2.contains("combination") })
    }

    func testFourKFlatPasses() {
        let text = dump(["StoredWidth": "3996", "StoredHeight": "2160", "Xsize": "3996", "Ysize": "2160",
                         "XTsize": "3996", "YTsize": "2160", "Rsize": "4",
                         "PictureEssenceCoding": "060e2b34.04010109.04010202.03010104"])
        XCTAssertTrue(run(fact(text)).isEmpty, "\(run(fact(text)))")
    }

    func testNTSCRateIsNotAFormat() {
        let r = run(fact(dump(["SampleRate": "24000/1001", "EditRate": "24000/1001"])))
        XCTAssertTrue(r.contains { $0.0 == "FORMAT" && $0.1 == .warning && $0.2.contains("frame rate") })
        XCTAssertFalse(r.contains { $0.0 == "RATE" }, "one rule says a rate is outside ST 429-2, not two")
    }

    func testARateOutsideTheStandardIsReportedEvenWhenTheSizeIsNotAFormat() {
        // 1920×1080 fills the 2K height (FILL passes), is no Table 1 size,
        // and 24000/1001 is no Table 1 rate: both are said.
        let r = run(fact(dump(["StoredWidth": "1920", "Xsize": "1920", "XTsize": "1920",
                               "SampleRate": "24000/1001", "EditRate": "24000/1001"])))
        let format = r.filter { $0.0 == "FORMAT" }
        XCTAssertEqual(format.count, 2, "\(r)")
        XCTAssertTrue(format.contains { $0.2.contains("picture size") })
        XCTAssertTrue(format.contains { $0.2.contains("frame rate") })
        XCTAssertFalse(r.contains { $0.0 == "RATE" })
    }

    // MARK: Essence element key (ST 429-4 §7.2, Table 1)

    func testClipWrappedElementKey() {
        var k = Self.goodKey; k[14] = 0x09
        XCTAssertTrue(run(fact(dump(), key: k)).contains { $0.0 == "EEKEY" && $0.1 == .error })
    }

    func testEncryptedTripletCarriesTheSourceKey() {
        // CryptographicContextLink (16), PlaintextOffset (8), SourceKey (16), SourceLength (8).
        var v: [UInt8] = [0x83, 0, 0, 16] + Array(repeating: 0xAA, count: 16)
        v += [0x83, 0, 0, 8] + Array(repeating: 0, count: 8)
        v += [0x83, 0, 0, 16] + Self.goodKey
        v += [0x83, 0, 0, 8] + Array(repeating: 0, count: 8)
        XCTAssertEqual(EssenceElementKey.sourceKey(v), Self.goodKey)
    }

    func testKeyWalkFindsTheFirstElement() throws {
        // A fill item, then a picture element.
        let fill: [UInt8] = [0x06, 0x0E, 0x2B, 0x34, 0x01, 0x01, 0x01, 0x02, 0x03, 0x01, 0x02, 0x10, 0x01, 0x00, 0x00, 0x00]
        var bytes = fill + [0x83, 0, 0, 4] + [0, 0, 0, 0]
        bytes += Self.goodKey + [0x83, 0, 0, 2] + [0xFF, 0x4F]
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("eekey-\(UUID()).mxf")
        try Data(bytes).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let found = EssenceElementKey.first(in: url)
        XCTAssertEqual(found?.key, Self.goodKey)
        XCTAssertEqual(found?.fromTriplet, false)
    }

    // MARK: Exact wavelet levels (ISO/IEC 15444-1 Amd.1 cinema profiles)

    func testExactLevelsIsItsOwnFinding() {
        var f = J2KCinemaProfileTests.Frame(); f.levels = 4
        let keys = J2KCinemaProfile.check(J2KCodestream.parse(f.bytes()), fps: 24).map(\.key)
        XCTAssertTrue(keys.contains("levels-exact"))
        XCTAssertFalse(keys.contains("levels"))
        f.levels = 6
        let over = J2KCinemaProfile.check(J2KCodestream.parse(f.bytes()), fps: 24).map(\.key)
        XCTAssertTrue(over.contains("levels"))
        XCTAssertFalse(over.contains("levels-exact"), "out of range is reported once, by the range rule")
    }

    // MARK: A real file

    /// asdcp-info's output for a real track file, when one is at hand:
    /// `ALPHADCP_TEST_MXF_DUMP=/path/to/dump.txt` (from `asdcp-info -i -H -d`).
    func testRealDumpPasses() throws {
        guard let path = ProcessInfo.processInfo.environment["ALPHADCP_TEST_MXF_DUMP"] else {
            throw XCTSkip("Set ALPHADCP_TEST_MXF_DUMP to an asdcp-info -i -H -d dump of a conformant picture MXF.")
        }
        let text = try String(contentsOfFile: path, encoding: .utf8)
        let r = run(fact(text))
        XCTAssertTrue(r.isEmpty, "\(r)")
    }
}
