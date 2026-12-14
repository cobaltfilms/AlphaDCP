import XCTest
@testable import AlphaDCPValidation
import AlphaSubDCPRead

/// The cinema-profile checks against codestreams built marker by marker, so
/// each test states exactly which field is wrong. A real frame's packet data
/// is irrelevant here — only markers are read — so tile-parts carry filler.
final class J2KCinemaProfileTests: XCTestCase {

    // MARK: A conformant frame, and the knobs to break it

    struct Frame {
        var width = 1998, height = 1080
        var rsiz: UInt16 = 3
        var components = 3
        var ssiz: UInt8 = 0x0B          // 12-bit unsigned
        var progression: UInt8 = 4      // CPRL
        var layers: UInt16 = 1
        var levels: UInt8 = 5
        var xcb: UInt8 = 3, ycb: UInt8 = 3
        var cbStyle: UInt8 = 0
        var transform: UInt8 = 0
        var precincts: [UInt8]? = nil   // nil = 0x77 then 0x88…
        var guardBits: UInt8 = 1
        var qStyle: UInt8 = 2
        var withTLM = true
        var mainPOC: [[Int]]? = nil      // [rs, cs, lye, re, ce, p]
        var tilePartBytes: [Int] = [1000, 1000, 1000]
        var codInTilePart = false

        func bytes() -> [UInt8] {
            var b: [UInt8] = [0xFF, 0x4F]
            func u16(_ v: Int) -> [UInt8] { [UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)] }
            func u32(_ v: Int) -> [UInt8] { [UInt8((v >> 24) & 0xFF), UInt8((v >> 16) & 0xFF),
                                             UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)] }
            func segment(_ marker: Int, _ body: [UInt8]) -> [UInt8] { u16(marker) + u16(body.count + 2) + body }

            var siz = u16(Int(rsiz)) + u32(width) + u32(height) + u32(0) + u32(0)
                + u32(width) + u32(height) + u32(0) + u32(0) + u16(components)
            for _ in 0 ..< components { siz += [ssiz, 1, 1] }
            b += segment(0xFF51, siz)

            let pp = precincts ?? (0 ... Int(levels)).map { $0 == 0 ? 0x77 : 0x88 }
            let cod: [UInt8] = [0x01, progression] + u16(Int(layers)) + [1, levels, xcb, ycb, cbStyle, transform] + pp
            b += segment(0xFF52, cod)
            let steps = 3 * Int(levels) + 1
            b += segment(0xFF5C, [guardBits << 5 | qStyle] + Array(repeating: 0x40, count: steps * 2))
            if let poc = mainPOC {
                var body: [UInt8] = []
                for p in poc { body += [UInt8(p[0]), UInt8(p[1])] + u16(p[2]) + [UInt8(p[3]), UInt8(p[4]), UInt8(p[5])] }
                b += segment(0xFF5F, body)
            }
            // Tile-part lengths, filled once the tile-parts are sized.
            let codTP: [UInt8] = codInTilePart ? segment(0xFF52, cod) : []
            let parts = tilePartBytes.enumerated().map { i, n -> [UInt8] in
                let header = u16(0xFF90) + u16(10) + u16(0) + u32(0) + [UInt8(i), UInt8(tilePartBytes.count)]
                    + (i == 0 ? codTP : []) + u16(0xFF93)
                let fill = max(0, n - header.count)
                var tp = header + Array(repeating: 0x00, count: fill)
                let psot = tp.count
                tp.replaceSubrange(6 ..< 10, with: u32(psot))
                return tp
            }
            if withTLM {
                var body: [UInt8] = [0, 0x60]   // Ztlm 0, ST=2 (16-bit tile), SP=1 (32-bit length)
                for (i, p) in parts.enumerated() { body += u16(0) + u32(p.count); _ = i }
                b += segment(0xFF55, body)
            }
            for p in parts { b += p }
            b += [0xFF, 0xD9]
            return b
        }
    }

    func keys(_ f: Frame, fps: Double? = 24) -> Set<String> {
        Set(J2KCinemaProfile.check(J2KCodestream.parse(f.bytes()), fps: fps)
            .filter { $0.severity == .error }.map(\.key))
    }

    // MARK: Parsing

    func testParsesAConformantFrame() {
        let cs = J2KCodestream.parse(Frame().bytes())
        XCTAssertEqual(cs.problems, [])
        XCTAssertEqual(cs.size?.rsiz, 3)
        XCTAssertEqual(cs.size?.width, 1998)
        XCTAssertEqual(cs.cod?.style.levels, 5)
        XCTAssertEqual(cs.qcd?.guardBits, 1)
        XCTAssertEqual(cs.tileParts.count, 3)
        XCTAssertEqual(cs.tlm.count, 3)
        XCTAssertTrue(cs.hasEOC)
        XCTAssertEqual(cs.tilePartSizes, cs.tlm.map(\.length))
    }

    func testAConformantFramePasses() {
        XCTAssertEqual(keys(Frame()), [])
    }

    func testTruncatedCodestreamIsAFindingNotACrash() {
        let bytes = Array(Frame().bytes().prefix(120))
        let issues = J2KCinemaProfile.check(J2KCodestream.parse(bytes), fps: 24)
        XCTAssertTrue(issues.contains { $0.key == "malformed" })
    }

    func testNotACodestreamAtAll() {
        let issues = J2KCinemaProfile.check(J2KCodestream.parse([0x00, 0x01, 0x02]), fps: 24)
        XCTAssertTrue(issues.contains { $0.key == "malformed" })
    }

    // MARK: Profile

    func testRsizMustMatchTheImageSize() {
        var f = Frame(); f.rsiz = 4
        XCTAssertTrue(keys(f).contains("rsiz-size"))
        f.rsiz = 0
        XCTAssertTrue(keys(f).contains("rsiz"))
    }

    func testBitDepthAndComponents() {
        var f = Frame(); f.ssiz = 0x09   // 10-bit
        XCTAssertTrue(keys(f).contains("bit-depth"))
        f = Frame(); f.components = 4; f.tilePartBytes = [800, 800, 800]
        XCTAssertTrue(keys(f).contains("components"))
    }

    // MARK: Coding

    func testCodingParameters() {
        var f = Frame(); f.progression = 0
        XCTAssertTrue(keys(f).contains("progression"))
        f = Frame(); f.layers = 2
        XCTAssertTrue(keys(f).contains("layers"))
        f = Frame(); f.levels = 6
        XCTAssertTrue(keys(f).contains("levels"))
        f = Frame(); f.xcb = 4
        XCTAssertTrue(keys(f).contains("code-block-size"))
        f = Frame(); f.cbStyle = 0x01
        XCTAssertTrue(keys(f).contains("code-block-style"))
        f = Frame(); f.transform = 1
        XCTAssertTrue(keys(f).contains("wavelet"))
        f = Frame(); f.precincts = Array(repeating: 0x88, count: 6)
        XCTAssertTrue(keys(f).contains("precincts"))
        f = Frame(); f.qStyle = 1
        XCTAssertTrue(keys(f).contains("quantization"))
    }

    /// The defect easyDCP reports as "Guard bit for DCI 2K must be set to 1,
    /// for DCI 4K to 2."
    func testGuardBits() {
        var f = Frame(); f.guardBits = 2
        XCTAssertTrue(keys(f).contains("guard-bits"))
    }

    // MARK: Structure

    func testTileParts() {
        var f = Frame(); f.tilePartBytes = [3000]
        XCTAssertTrue(keys(f).contains("tile-part-count"))
    }

    func testTLMIsRequired() {
        var f = Frame(); f.withTLM = false
        XCTAssertTrue(keys(f).contains("tlm-missing"))
    }

    func testCodingMarkersOnlyInTheMainHeader() {
        var f = Frame(); f.codInTilePart = true
        XCTAssertTrue(keys(f).contains("tile-coding-markers"))
    }

    func testNoPOCIn2K() {
        var f = Frame(); f.mainPOC = [[0, 0, 1, 5, 3, 4]]
        XCTAssertTrue(keys(f).contains("poc-2k"))
    }

    // MARK: 4K

    func fourK() -> Frame {
        var f = Frame()
        f.width = 3996; f.height = 2160; f.rsiz = 4; f.levels = 6; f.guardBits = 2
        f.mainPOC = [[0, 0, 1, 6, 3, 4], [6, 0, 1, 7, 3, 4]]
        f.tilePartBytes = [1000, 1000, 1000, 1000, 1000, 1000]
        return f
    }

    func testAConformant4KFramePasses() {
        XCTAssertEqual(keys(fourK()), [])
    }

    func test4KNeedsItsPOC() {
        var f = fourK(); f.mainPOC = nil
        XCTAssertTrue(keys(f).contains("poc-4k"))
        f = fourK(); f.mainPOC = [[0, 0, 1, 5, 3, 4], [5, 0, 1, 7, 3, 4]]
        XCTAssertTrue(keys(f).contains("poc-4k-values"))
    }

    func test4KGuardBitsAndTileParts() {
        var f = fourK(); f.guardBits = 1
        XCTAssertTrue(keys(f).contains("guard-bits"))
        f = fourK(); f.tilePartBytes = [1000, 1000, 1000]
        XCTAssertTrue(keys(f).contains("tile-part-count"))
    }

    // MARK: Budget

    func testBudgetsAreDCIsAtEachRate() {
        XCTAssertEqual(J2KCinemaProfile.maxFrameBytes(fps: 24), 1_302_083)
        XCTAssertEqual(J2KCinemaProfile.maxFrameBytes(fps: 25), 1_250_000)
        XCTAssertEqual(J2KCinemaProfile.maxFrameBytes(fps: 48), 651_041)
        XCTAssertEqual(J2KCinemaProfile.maxComponentBytes(fps: 24), 1_041_666)
        XCTAssertEqual(J2KCinemaProfile.maxComponentBytes(fps: 60), 416_666)
    }

    func testAFrameOverBudget() {
        // 1.4 MB: over the 1 302 083-byte frame ceiling at 24 fps, while its
        // largest component (600 000) is under the 1 041 666 one…
        var f = Frame(); f.tilePartBytes = [600_000, 400_000, 400_000]
        XCTAssertTrue(keys(f, fps: 24).contains("frame-bytes"))
        XCTAssertFalse(keys(f, fps: 24).contains("component-bytes"))
        // …but not the 520 833 one at 48 fps.
        XCTAssertTrue(keys(f, fps: 48).contains("component-bytes"))
        XCTAssertFalse(keys(f, fps: nil).contains("frame-bytes"))
    }

    // MARK: Sampling

    func testProbePicksFirstLastAndASpread() {
        let picks = PictureEssenceScanner.frames(count: 1000, depth: .probe(framesPerTrack: 10))
        XCTAssertEqual(picks.count, 10)
        XCTAssertEqual(picks.first, 0)
        XCTAssertEqual(picks.last, 999)
        XCTAssertEqual(PictureEssenceScanner.frames(count: 5, depth: .probe(framesPerTrack: 10)), [0, 1, 2, 3, 4])
        XCTAssertEqual(PictureEssenceScanner.rate("24000 1001")!, 23.976, accuracy: 0.001)
        XCTAssertEqual(PictureEssenceScanner.rate("48 1"), 48)
    }

    // MARK: A real package

    /// `ALPHADCP_TEST_J2C_DCP=/path/to/package swift test --filter J2KCinemaProfileTests`
    /// — a package easyDCP passed must pass here too, frame for frame.
    func testRealPackagePasses() throws {
        guard let path = ProcessInfo.processInfo.environment["ALPHADCP_TEST_J2C_DCP"] else {
            throw XCTSkip("Set ALPHADCP_TEST_J2C_DCP to a DCP folder.")
        }
        let deep = ProcessInfo.processInfo.environment["ALPHADCP_TEST_J2C_ALL"] != nil
        // An encrypted package needs its key digest: ALPHADCP_TEST_J2C_KEYS=/path/to.dcpdig
        var keys: [Data] = []
        if let digest = ProcessInfo.processInfo.environment["ALPHADCP_TEST_J2C_KEYS"] {
            keys = try DCPKeyBundle.loadAny(from: URL(fileURLWithPath: digest)).keys
                .compactMap { Self.hex($0.keyHex) }
        }
        // The picture header rules need asdcp-info; outside an app bundle,
        // point at one: ALPHADCP_ASDCP_INFO=/path/to/asdcp-info
        if let tool = ProcessInfo.processInfo.environment["ALPHADCP_ASDCP_INFO"] {
            MXFProbe.asdcpInfoOverride = tool
        }
        let options = ValidationOptions(hashPolicy: .none, inspectTimedTextEssence: false,
                                        inspectSoundEssence: false, contentKeys: keys,
                                        j2kScan: deep ? .all : .standardProbe)
        let report = ValidationEngine.validate(packageURL: URL(fileURLWithPath: path), options: options)
        let picture = report.outcomes.filter {
            ["J2C", "DCI-J2C", "MXF-PIC", "DCI-MXF-PIC"].contains(where: $0.rule.hasPrefix)
        }
        for row in picture {
            print("[\(row.status.rawValue)] \(row.name)")
            for f in row.findings { print("    \(f.severity.rawValue): \(f.message) — \(f.detail ?? "")") }
        }
        XCTAssertFalse(picture.isEmpty)
        XCTAssertEqual(picture.flatMap(\.findings).filter { $0.severity == .error }.map(\.message), [])
    }

    static func hex(_ s: String) -> Data? {
        var out = Data()
        var it = s.makeIterator()
        while let a = it.next(), let b = it.next() {
            guard let v = UInt8(String([a, b]), radix: 16) else { return nil }
            out.append(v)
        }
        return out.count == 16 ? out : nil
    }
}
