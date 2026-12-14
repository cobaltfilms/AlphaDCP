import Foundation
import AlphaSubCore
import AlphaSubDCPRead

// MARK: - The picture track file's MXF header, as asdcp-info prints it
//
// `MXFProbe` reads the same tool's output, but for a different job: classify a
// track file and lift a handful of typed fields. It throws away the output of
// any file asdcp-info will not open as AS-DCP — which is exactly the file a
// conformance check most needs to describe (an OP1a export, a clip-wrapped
// picture). It also matches keys by prefix, so `EssenceContainer` collides
// with the Preface's `EssenceContainers:` list.
//
// This reader keeps whatever was printed and parses it by *set*: every header
// metadata set starts with a line
//
//     060e2b34.02530101.0d010101.01012900  len:     249 (RGBAEssenceDescriptor)
//
// and its properties follow as `Name = value`, or as `Name:` and an indented
// list of ULs/UUIDs. The `-d` summary at the end uses `Name: value`; it is kept
// apart, because a value written in the file and a value asdcp-info derived
// for its summary are not the same evidence.

public struct MXFHeaderDump: Sendable, Equatable {

    public struct MetadataSet: Sendable, Equatable {
        public var name: String
        /// First value of each `Name = value` property, as printed.
        public var fields: [String: String]
        /// `Name:` followed by indented ULs or UUIDs.
        public var lists: [String: [String]]
    }

    /// First line: "SMPTE 429 file essence type is JPEG 2000 pictures, (2300 edit units)."
    public var essenceLine: String?
    public var sets: [MetadataSet] = []
    /// `Name: value` lines of the `-d` summary.
    public var summary: [String: String] = [:]
    /// asdcp-info could not open the file as AS-DCP ("File is not AS-DCP") and
    /// printed only the partition pack, identification and source package.
    public var notASDCP = false

    public init() {}

    // MARK: Parsing

    public static func parse(_ text: String) -> MXFHeaderDump {
        var dump = MXFHeaderDump()
        var current: MetadataSet?
        var listKey: String?

        func flush() {
            if let c = current { dump.sets.append(c) }
            current = nil
            listKey = nil
        }

        for raw in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let line = String(raw)
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { listKey = nil; continue }

            if dump.essenceLine == nil, trimmed.contains("essence type is") {
                dump.essenceLine = trimmed
                continue
            }
            if trimmed.hasPrefix("File is not AS-DCP") {
                dump.notASDCP = true
                continue
            }
            if let name = setHeader(trimmed) {
                flush()
                current = MetadataSet(name: name, fields: [:], lists: [:])
                continue
            }
            // An item of the list opened by the previous `Name:` line.
            if let key = listKey, line.first == " ", isULOrUUID(trimmed) {
                current?.lists[key, default: []].append(trimmed)
                continue
            }
            listKey = nil
            if let eq = trimmed.range(of: " = ") ?? trimmed.range(of: "= ") {
                let key = trimmed[..<eq.lowerBound].trimmingCharacters(in: .whitespaces)
                let value = trimmed[eq.upperBound...].trimmingCharacters(in: .whitespaces)
                if isPropertyName(key), current != nil, current?.fields[key] == nil {
                    current?.fields[key] = value
                }
                continue
            }
            if trimmed.hasSuffix(":") {
                let key = String(trimmed.dropLast()).trimmingCharacters(in: .whitespaces)
                // The partition pack prints "Essence Containers:" with a space;
                // the Preface prints "EssenceContainers:". Same thing.
                let normalized = key.replacingOccurrences(of: " ", with: "")
                if isPropertyName(normalized) {
                    if current == nil { current = MetadataSet(name: "", fields: [:], lists: [:]) }
                    listKey = normalized
                }
                continue
            }
            if let colon = trimmed.range(of: ": ") {
                let key = trimmed[..<colon.lowerBound].trimmingCharacters(in: .whitespaces)
                let value = trimmed[colon.upperBound...].trimmingCharacters(in: .whitespaces)
                if isPropertyName(key), dump.summary[key] == nil { dump.summary[key] = value }
            }
        }
        flush()
        return dump
    }

    /// "060e2b34.02530101.0d010101.01012900  len:     249 (RGBAEssenceDescriptor)" → name.
    private static func setHeader(_ line: String) -> String? {
        guard line.contains("len:"), let open = line.lastIndex(of: "("),
              line.hasSuffix(")"), isUL(String(line.prefix(35))) else { return nil }
        return String(line[line.index(after: open)..<line.index(before: line.endIndex)])
    }

    private static func isPropertyName(_ s: String) -> Bool {
        !s.isEmpty && s.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
            && s.first?.isLetter == true
    }

    static func isUL(_ s: String) -> Bool { ul(s) != nil }

    private static func isULOrUUID(_ s: String) -> Bool {
        isUL(s) || UUID(uuidString: s) != nil
    }

    /// "060e2b34.04010102.0d010201.10000000" → 16 bytes.
    public static func ul(_ s: String) -> [UInt8]? {
        let hex = s.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ".", with: "")
        guard hex.count == 32, s.filter({ $0 == "." }).count == 3 else { return nil }
        var out: [UInt8] = []
        var i = hex.startIndex
        while i < hex.endIndex {
            let j = hex.index(i, offsetBy: 2)
            guard let b = UInt8(hex[i..<j], radix: 16) else { return nil }
            out.append(b)
            i = j
        }
        return out
    }

    // MARK: Lookups

    public func sets(named name: String) -> [MetadataSet] { sets.filter { $0.name == name } }

    /// Partition packs are named after their kind: ClosedCompleteHeader,
    /// OpenIncompleteBody, CompleteFooter…
    public var partitionPacks: [MetadataSet] {
        sets.filter { s in
            ["Header", "Body", "Footer"].contains { s.name.hasSuffix($0) } && s.fields["OperationalPattern"] != nil
        }
    }

    public var preface: MetadataSet? { sets(named: "Preface").first }

    /// The picture's file descriptor: an RGBA descriptor in a DCP, but read
    /// whatever picture descriptor class the file carries so a wrong class is
    /// reportable rather than invisible.
    public var pictureDescriptor: MetadataSet? {
        sets.first { $0.name == "RGBAEssenceDescriptor" }
            ?? sets.first { $0.name == "CDCIEssenceDescriptor" }
            ?? sets.first { $0.name.hasSuffix("PictureEssenceDescriptor") }
    }

    public var jpeg2000SubDescriptor: MetadataSet? { sets(named: "JPEG2000PictureSubDescriptor").first }

    public var isStereoscopic: Bool {
        essenceLine?.localizedCaseInsensitiveContains("stereoscopic") == true
    }

    public var isEncrypted: Bool { !sets(named: "CryptographicContext").isEmpty }

    /// The edit rate of the picture track: asdcp-info's own summary first,
    /// then the first Track set. Never the SampleRate — on a 3D file the two
    /// differ (24/1 against 48/1) and the difference is what gets checked.
    public var editRate: Rational? {
        if let s = summary["EditRate"], let r = Rational(s) { return r }
        return sets(named: "Track").lazy.compactMap { $0.fields["EditRate"].flatMap(Rational.init) }.first
    }

    public func int(_ set: MetadataSet?, _ key: String) -> Int? {
        set?.fields[key].flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
    }

    public func rational(_ set: MetadataSet?, _ key: String) -> Rational? {
        set?.fields[key].flatMap(Rational.init)
    }

    public func ulField(_ set: MetadataSet?, _ key: String) -> [UInt8]? {
        set?.fields[key].flatMap(MXFHeaderDump.ul)
    }

    public struct Rational: Sendable, Equatable, CustomStringConvertible {
        public var num: Int
        public var den: Int
        public init(_ num: Int, _ den: Int) { self.num = num; self.den = den }
        /// "24/1" (dump) or "24 1" (CPL notation).
        public init?(_ s: String) {
            let parts = s.split(whereSeparator: { $0 == "/" || $0 == " " })
            guard parts.count == 2, let n = Int(parts[0]), let d = Int(parts[1]) else { return nil }
            num = n; den = d
        }
        public var isValid: Bool { num > 0 && den > 0 }
        public var value: Double { Double(num) / Double(den) }
        /// Equal as numbers: 48/2 is 24/1.
        public func same(as o: Rational) -> Bool { num * o.den == o.num * den }
        public var description: String { den == 1 ? "\(num)" : "\(num)/\(den)" }
    }
}

// MARK: - Running asdcp-info

enum PictureHeaderProbe {

    enum Outcome {
        case dump(MXFHeaderDump)
        case failed(String)
    }

    /// The bundled asdcp-info, the same lookup `MXFProbe` uses, with its test
    /// override honoured so one setting drives both readers.
    static var asdcpInfo: String? {
        if let o = MXFProbe.asdcpInfoOverride { return o }
        let fm = FileManager.default
        for root in AppPaths.bundledToolRoots {
            let p = root.appendingPathComponent("asdcp/asdcp-info").path
            if fm.isExecutableFile(atPath: p) { return p }
        }
        for p in ["/opt/homebrew/bin/asdcp-info", "/usr/local/bin/asdcp-info"]
        where fm.isExecutableFile(atPath: p) { return p }
        return nil
    }

    /// Header only — asdcp-info reads the header partition, so a 120 GB
    /// feature costs what a 1 MB trailer does.
    static func read(_ url: URL) -> Outcome {
        guard let tool = asdcpInfo else { return .failed("the bundled asdcp-info tool is missing") }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: tool)
        proc.arguments = ["-i", "-H", "-d", url.path]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        do { try proc.run() } catch { return .failed("asdcp-info could not start: \(error.localizedDescription)") }
        let timeout = DispatchWorkItem { proc.terminate() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 20, execute: timeout)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        timeout.cancel()
        // A killed run printed a fragment; judging a fragment would report the
        // properties it never reached as missing.
        if proc.terminationReason == .uncaughtSignal {
            return .failed("asdcp-info did not finish within 20 s")
        }
        let text = String(decoding: data, as: UTF8.self)
        let dump = MXFHeaderDump.parse(text)
        guard !dump.sets.isEmpty else {
            let first = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? "no output"
            return .failed("asdcp-info printed no MXF header (\(first))")
        }
        return .dump(dump)
    }
}

// MARK: - The essence element key

enum EssenceElementKey {

    /// The 16-byte key of the first picture essence element, found by walking
    /// the file's KLV packets from the start. For a 429-6 encrypted file the
    /// first element is the encrypted triplet, whose value carries the
    /// original key in clear (`SourceKey`) — so the check runs without the
    /// content key.
    ///
    /// Nil when no essence element turns up before the walk limit (a file
    /// whose header partition is larger than any real DCP's).
    static func first(in url: URL, maxPackets: Int = 20_000) -> (key: [UInt8], fromTriplet: Bool)? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        var offset: UInt64 = 0
        for _ in 0 ..< maxPackets {
            guard (try? h.seek(toOffset: offset)) != nil,
                  let head = try? h.read(upToCount: 25), head.count >= 17 else { return nil }
            let key = Array(head.prefix(16))
            guard key.starts(with: [0x06, 0x0E, 0x2B, 0x34]),
                  let (length, berSize) = ber(Array(head.dropFirst(16))) else { return nil }
            let valueStart = offset + 16 + UInt64(berSize)

            if isEncryptedTriplet(key) {
                guard (try? h.seek(toOffset: valueStart)) != nil,
                      let v = try? h.read(upToCount: 96) else { return nil }
                return sourceKey(Array(v)).map { ($0, true) }
            }
            if isEssenceElement(key) { return (key, false) }
            offset = valueStart + length
        }
        return nil
    }

    /// A GC essence element: 06.0E.2B.34.01.02.01.xx.0D.01.03.01.…
    static func isEssenceElement(_ k: [UInt8]) -> Bool {
        k.count == 16 && k[4] == 0x01 && k[5] == 0x02 && k[6] == 0x01
            && Array(k[8 ... 11]) == [0x0D, 0x01, 0x03, 0x01]
    }

    /// ST 429-6 encrypted triplet: 06.0E.2B.34.02.04.01.xx.0D.01.03.01.02.7E.01.00.
    static func isEncryptedTriplet(_ k: [UInt8]) -> Bool {
        k.count == 16 && k[4] == 0x02 && k[5] == 0x04 && k[6] == 0x01
            && Array(k[8 ... 15]) == [0x0D, 0x01, 0x03, 0x01, 0x02, 0x7E, 0x01, 0x00]
    }

    /// ST 429-6 triplet value: CryptographicContextLink, PlaintextOffset,
    /// SourceKey, SourceLength…, each preceded by its BER length.
    static func sourceKey(_ v: [UInt8]) -> [UInt8]? {
        var i = 0
        for item in 0 ..< 3 {
            guard i < v.count, let (len, size) = ber(Array(v[i...])) else { return nil }
            i += size
            if item == 2 {
                guard len == 16, i + 16 <= v.count else { return nil }
                return Array(v[i ..< i + 16])
            }
            i += Int(len)
        }
        return nil
    }

    /// BER length → (length, bytes the length itself took).
    static func ber(_ b: [UInt8]) -> (UInt64, Int)? {
        guard let first = b.first else { return nil }
        if first < 0x80 { return (UInt64(first), 1) }
        let n = Int(first & 0x7F)
        guard n >= 1, n <= 8, b.count > n else { return nil }
        var len: UInt64 = 0
        for k in 1 ... n { len = (len << 8) | UInt64(b[k]) }
        return (len, n + 1)
    }
}
