import XCTest
import AlphaSubCore
@testable import AlphaDCPValidation

/// The validator's XML never loads or expands entities (security review
/// 2026-12-01, DCP-H1). TimedTextFonts parsed subtitle documents with
/// `options: []` (an external `file://` entity's text came back as a font
/// reference), and the other loaders stopped external entities but still
/// expanded a nested bomb to 10^9 characters.
final class UntrustedXMLTests: XCTestCase {

    private var dir: URL!
    private var secret: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dcp-untrusted-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        secret = dir.appendingPathComponent("leaf.key")
        try Data("SECRET-KEY-MATERIAL".utf8).write(to: secret)
    }

    override func tearDown() {
        if let dir { try? FileManager.default.removeItem(at: dir) }
    }

    private var external: String { "<!ENTITY x SYSTEM \"\(secret.absoluteString)\">" }

    private var bomb: String {
        var s = "<!ENTITY a \"aaaaaaaaaa\">"
        var previous = "a"
        for i in 1...8 {
            s += "<!ENTITY b\(i) \"" + String(repeating: "&\(previous);", count: 10) + "\">"
            previous = "b\(i)"
        }
        return s + "<!ENTITY x \"&b8;\">"
    }

    private func subtitle(_ declarations: String) -> Data {
        Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE SubtitleReel [ \(declarations) ]>
        <SubtitleReel xmlns="http://www.smpte-ra.org/schemas/428-7/2014/DCST">
          <LoadFont ID="f">&x;</LoadFont>
        </SubtitleReel>
        """.utf8)
    }

    func testFontReferencesNeverCarryAnEntity() {
        XCTAssertEqual(PackageContextBuilder.loadFontReferences(subtitle(external)), [])
        let start = Date()
        XCTAssertEqual(PackageContextBuilder.loadFontReferences(subtitle(bomb)), [])
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
        // The same document without a DTD still yields its reference.
        let plain = Data("""
        <SubtitleReel xmlns="http://www.smpte-ra.org/schemas/428-7/2014/DCST">
          <LoadFont ID="f">urn:uuid:bc3082c5-5431-46d6-8112-b6e60b9c401b</LoadFont></SubtitleReel>
        """.utf8)
        XCTAssertEqual(PackageContextBuilder.loadFontReferences(plain), ["urn:uuid:bc3082c5-5431-46d6-8112-b6e60b9c401b"])
    }

    func testValidatorLoaderRefusesEntityDocumentsQuickly() throws {
        for (name, declarations) in [("external", external), ("bomb", bomb)] {
            let url = dir.appendingPathComponent("CPL_\(name).xml")
            try Data("""
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE CompositionPlaylist [ \(declarations) ]>
            <CompositionPlaylist xmlns="http://www.smpte-ra.org/schemas/429-7/2006/CPL"><Issuer>&x;</Issuer></CompositionPlaylist>
            """.utf8).write(to: url)
            let start = Date()
            guard case .failure = XMLKit.load(url) else { return XCTFail(name) }
            XCTAssertLessThan(Date().timeIntervalSince(start), 1, name)
        }
    }

    func testSharedLoaderKeepsItsRules() {
        XCTAssertNoThrow(try UntrustedXML.document(data: Data("<!DOCTYPE xmeml><xmeml/>".utf8)))
        XCTAssertThrowsError(try UntrustedXML.document(data: Data("<!DOCTYPE r SYSTEM \"x.dtd\"><r/>".utf8)))
        let utf7 = "<?xml version=\"1.0\" encoding=\"UTF-7\"?><r/>"
        XCTAssertThrowsError(try UntrustedXML.document(data: Data(utf7.utf8)))
        let utf16 = "<?xml version=\"1.0\" encoding=\"UTF-16\"?><!DOCTYPE r [<!ENTITY x \"y\">]><r>&x;</r>"
        XCTAssertThrowsError(try UntrustedXML.document(data: utf16.data(using: .utf16)!))
    }

    // MARK: A declaration that changes the encoding mid-file (review, 2026-12-01)

    /// A UTF-16 byte-order mark and declaration naming `name`, then `tail` as
    /// raw bytes (padded to whole UTF-16 code units).
    private func switched(bom: [UInt8], _ encoding: String.Encoding, declaring name: String, tail: Data) -> Data {
        var rest = tail
        if rest.count % 2 == 1 { rest.append(0x20) }
        return Data(bom) + "<?xml version=\"1.0\" encoding=\"\(name)\"?>\n".data(using: encoding)! + rest
    }

    /// libxml2 detects UTF-16, reads the declaration, and switches to the
    /// encoding it names for the rest of the input: decoded whole as UTF-16
    /// the ASCII tail showed no "<!ENTITY", so the check passed and the
    /// parser expanded the bomb (516 bytes → 10^8 characters).
    func testAUTF16DeclarationCannotHandTheRestOfTheFileToAnotherEncoding() throws {
        let entity = "<!DOCTYPE CompositionPlaylist [<!ENTITY x \"EXPANDED\">]><CompositionPlaylist><Issuer>&x;</Issuer></CompositionPlaylist>"
        let heads: [([UInt8], String.Encoding)] = [([0xFF, 0xFE], .utf16LittleEndian), ([0xFE, 0xFF], .utf16BigEndian),
                                                   ([], .utf16LittleEndian), ([], .utf16BigEndian)]
        for (bom, encoding) in heads {
            for name in ["ISO-8859-1", "US-ASCII", "windows-1252", "UTF-7"] {
                let data = switched(bom: bom, encoding, declaring: name, tail: Data(entity.utf8))
                XCTAssertThrowsError(try UntrustedXML.document(data: data), "\(name) \(encoding)") {
                    XCTAssertEqual($0 as? UntrustedXML.Refusal, .unsupportedEncoding(name))
                }
            }
            // Whatever the check does accept, the parser must not expand.
            for name in ["UTF-8", "UTF-16", "UTF-16LE", "UTF-16BE"] {
                for tail in [Data(entity.utf8), entity.data(using: .utf16LittleEndian)!, entity.data(using: .utf16BigEndian)!] {
                    let data = switched(bom: bom, encoding, declaring: name, tail: tail)
                    guard (try? UntrustedXML.check(data)) != nil else { continue }
                    let parsed = try? XMLDocument(data: data, options: UntrustedXML.requiredOptions)
                    XCTAssertNotEqual(parsed?.rootElement()?.stringValue, "EXPANDED", "\(name) \(encoding)")
                }
            }
        }

        // The validator's loader, with the nested bomb through the same door.
        let url = dir.appendingPathComponent("CPL_switched.xml")
        let declarations = "<!DOCTYPE CompositionPlaylist [ \(bomb) ]><CompositionPlaylist><Issuer>&x;</Issuer></CompositionPlaylist>"
        try switched(bom: [0xFF, 0xFE], .utf16LittleEndian, declaring: "ISO-8859-1",
                     tail: Data(declarations.utf8)).write(to: url)
        let start = Date()
        guard case .failure = XMLKit.load(url) else { return XCTFail("the switched CPL was loaded") }
        XCTAssertLessThan(Date().timeIntervalSince(start), 1, "refused, not expanded")

        // An honest UTF-16 document still loads.
        let honest = Data([0xFF, 0xFE]) + "<?xml version=\"1.0\" encoding=\"UTF-16\"?><r>é ok</r>".data(using: .utf16LittleEndian)!
        XCTAssertEqual(try UntrustedXML.document(data: honest).rootElement()?.stringValue, "é ok")
    }
}
