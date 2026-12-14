import XCTest
@testable import AlphaDCPKit

/// A master MXF (OP1a — a PAD, an Avid or Resolve export) is a video for
/// Create Picture from Video; DCP essence (always OP-Atom) goes to the Assets.
final class MXFMasterTests: XCTestCase {

    /// A header partition pack whose operational pattern UL ends in `op`.
    private func header(op: UInt8) -> Data {
        var d = Data([0x06, 0x0E, 0x2B, 0x34, 0x02, 0x05, 0x01, 0x01, 0x0D, 0x01, 0x02, 0x01, 0x01, 0x02, 0x04, 0x00,
                      0x83, 0x00, 0x00, 0x58])
        d.append(Data(repeating: 0, count: 64))
        d.append(contentsOf: [0x06, 0x0E, 0x2B, 0x34, 0x04, 0x01, 0x01, 0x01, 0x0D, 0x01, 0x02, 0x01, op, 0x01, 0x09, 0x00])
        d.append(Data(repeating: 0, count: 200))
        return d
    }

    func testOperationalPatternIsReadAtTheOffsetRealFilesUse() {
        // The bytes read off the OODE PAD and a DCP's track files: both put the
        // OP UL at offset 84, OP1a 0x01 and OP-Atom 0x10.
        let pad = header(op: 0x01), essence = header(op: 0x10)
        XCTAssertEqual([UInt8](pad)[84 + 12], 0x01)
        XCTAssertEqual(MXFMaster.operationalPattern(inHeader: pad), 0x01)
        XCTAssertEqual(MXFMaster.operationalPattern(inHeader: essence), 0x10)
        XCTAssertNil(MXFMaster.operationalPattern(inHeader: Data("not an mxf".utf8)))
    }

    func testAMasterIsAVideoAndDCPEssenceIsNot() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let pad = dir.appendingPathComponent("PAD.mxf"), j2c = dir.appendingPathComponent("j2c_x.mxf")
        try header(op: 0x01).write(to: pad)
        try header(op: 0x10).write(to: j2c)

        XCTAssertTrue(MXFMaster.isMaster(pad))
        XCTAssertFalse(MXFMaster.isMaster(j2c))
        XCTAssertTrue(DCPVideoAudio.isVideoContainer(pad.path), "its sound is read out like a QuickTime's")
        XCTAssertFalse(DCPVideoAudio.isVideoContainer(j2c.path))
        XCTAssertTrue(DCPVideoAudio.isVideoContainer("/x/a.mov"))
        XCTAssertFalse(MXFMaster.isMaster(dir.appendingPathComponent("missing.mxf")))
    }

    /// `ALPHADCP_MXF_MASTER_SAMPLE=/path/to/PAD.mxf` — a real master, read
    /// through AVFoundation once Pro Video Formats is registered.
    func testARealMasterIsRecognisedAndHasSound() throws {
        guard let path = ProcessInfo.processInfo.environment["ALPHADCP_MXF_MASTER_SAMPLE"] else {
            throw XCTSkip("set ALPHADCP_MXF_MASTER_SAMPLE to an OP1a MXF")
        }
        ProVideoFormats.register()
        let url = URL(fileURLWithPath: path)
        XCTAssertTrue(MXFMaster.isMaster(url))
        XCTAssertNotNil(DCPVideoAudio.layout(of: url), "the master's sound tracks are found")
    }
}
