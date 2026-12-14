import Foundation

// MARK: - A JPEG 2000 codestream, as its markers describe it
//
// A DCP picture frame is one ISO 15444-1 codestream: a main header (SOC, SIZ,
// COD, QCD, …), then one or more tile-parts (SOT … SOD, then packet data),
// then EOC. Everything the cinema profiles constrain — profile, size, wavelet,
// code-blocks, precincts, quantisation, progression, tile-part layout, byte
// budgets — is stated in those markers. None of it needs the image decoded.
//
// So this reads markers and nothing else. It never decodes a code-block, and
// it skips each tile-part's packet data by its Psot length, which is why a
// whole feature can be walked in the time it takes to read it off disk.
//
// Tolerant by construction, like the XML parsers: a truncated or garbled
// codestream yields whatever was readable plus `problems`, never a throw. A
// validator that dies on a broken frame has no report to give about it.

public struct J2KCodestream: Sendable, Equatable {

    public struct Component: Sendable, Equatable {
        /// Ssiz: bit 7 = signed, bits 0–6 = precision − 1.
        public var ssiz: UInt8
        public var xrsiz: UInt8
        public var yrsiz: UInt8
        public var bitDepth: Int { Int(ssiz & 0x7F) + 1 }
        public var isSigned: Bool { ssiz & 0x80 != 0 }
    }

    /// SIZ (A.5.1).
    public struct Size: Sendable, Equatable {
        public var rsiz: UInt16
        public var xsiz: UInt32, ysiz: UInt32
        public var xosiz: UInt32, yosiz: UInt32
        public var xtsiz: UInt32, ytsiz: UInt32
        public var xtosiz: UInt32, ytosiz: UInt32
        public var components: [Component]

        public var width: Int { Int(xsiz) - Int(xosiz) }
        public var height: Int { Int(ysiz) - Int(yosiz) }
        public var tilesAcross: Int {
            xtsiz == 0 ? 0 : Int((UInt64(xsiz) - UInt64(xtosiz) + UInt64(xtsiz) - 1) / UInt64(xtsiz))
        }
        public var tilesDown: Int {
            ytsiz == 0 ? 0 : Int((UInt64(ysiz) - UInt64(ytosiz) + UInt64(ytsiz) - 1) / UInt64(ytsiz))
        }
    }

    /// The coding-style fields COD and COC share (A.6.1, A.6.2).
    public struct CodingStyle: Sendable, Equatable {
        /// Number of decomposition levels (NL).
        public var levels: Int
        /// Code-block width/height exponent offsets: size = 2^(value + 2).
        public var xcb: UInt8, ycb: UInt8
        public var codeBlockStyle: UInt8
        /// 0 = 9-7 irreversible, 1 = 5-3 reversible.
        public var transform: UInt8
        /// One byte per resolution level, LL first: PPx in the low nibble,
        /// PPy in the high. Empty when the default (maximal) precincts apply.
        public var precincts: [UInt8]

        public var codeBlockWidth: Int { 1 << (Int(xcb) + 2) }
        public var codeBlockHeight: Int { 1 << (Int(ycb) + 2) }
    }

    /// COD (A.6.1).
    public struct CodingDefault: Sendable, Equatable {
        public var scod: UInt8
        /// 0 LRCP, 1 RLCP, 2 RPCL, 3 PCRL, 4 CPRL.
        public var progression: UInt8
        public var layers: UInt16
        public var mct: UInt8
        public var style: CodingStyle

        public var userDefinedPrecincts: Bool { scod & 0x01 != 0 }
        public var usesSOP: Bool { scod & 0x02 != 0 }
        public var usesEPH: Bool { scod & 0x04 != 0 }
    }

    /// COC (A.6.2).
    public struct CodingComponent: Sendable, Equatable {
        public var component: Int
        public var scoc: UInt8
        public var style: CodingStyle
    }

    /// QCD / QCC (A.6.4, A.6.5).
    public struct Quantization: Sendable, Equatable {
        /// nil for QCD; the component index for QCC.
        public var component: Int?
        public var sqcd: UInt8
        /// 0 none, 1 scalar derived, 2 scalar expounded.
        public var style: UInt8 { sqcd & 0x1F }
        public var guardBits: Int { Int(sqcd >> 5) }
        public var stepCount: Int
    }

    /// One progression of a POC marker (A.6.6).
    public struct Progression: Sendable, Equatable {
        public var rspoc: Int, cspoc: Int, lyepoc: Int, repoc: Int, cepoc: Int, ppoc: UInt8
    }

    /// One SOT…(next SOT or EOC) span (A.4.2).
    public struct TilePart: Sendable, Equatable {
        public var tileIndex: Int
        /// Psot: SOT marker to end of this tile-part's data. 0 = to EOC.
        public var length: Int
        public var partIndex: Int
        /// TNsot: 0 when the writer did not say.
        public var partCount: Int
        /// Byte offset of the SOT marker in the codestream.
        public var offset: Int
        /// Marker codes found between SOT and SOD.
        public var headerMarkers: [UInt16]
        public var pocs: [Progression]
    }

    /// One TLM entry (A.7.1).
    public struct TilePartLength: Sendable, Equatable {
        public var tileIndex: Int?
        public var length: Int
    }

    public var size: Size?
    public var cod: CodingDefault?
    public var cocs: [CodingComponent] = []
    public var qcd: Quantization?
    public var qccs: [Quantization] = []
    /// Progressions from main-header POC markers, in order.
    public var mainPOCs: [Progression] = []
    public var mainPOCMarkerCount = 0
    /// Marker codes in the main header, in order (SOC excluded).
    public var mainHeaderMarkers: [UInt16] = []
    public var tlm: [TilePartLength] = []
    public var tileParts: [TilePart] = []
    public var hasEOC = false
    /// Total bytes, SOC through EOC.
    public var length: Int = 0
    /// Anything that stopped the walk or that a well-formed stream never does.
    public var problems: [String] = []

    // Marker codes.
    public static let SOC: UInt16 = 0xFF4F, SIZ: UInt16 = 0xFF51, COD: UInt16 = 0xFF52,
                      COC: UInt16 = 0xFF53, TLM: UInt16 = 0xFF55, PLM: UInt16 = 0xFF57,
                      PLT: UInt16 = 0xFF58, QCD: UInt16 = 0xFF5C, QCC: UInt16 = 0xFF5D,
                      RGN: UInt16 = 0xFF5E, POC: UInt16 = 0xFF5F, PPM: UInt16 = 0xFF60,
                      PPT: UInt16 = 0xFF61, CRG: UInt16 = 0xFF63, COM: UInt16 = 0xFF64,
                      SOT: UInt16 = 0xFF90, SOD: UInt16 = 0xFF93, EOC: UInt16 = 0xFFD9

    public static func name(_ marker: UInt16) -> String {
        switch marker {
        case SOC: return "SOC"; case SIZ: return "SIZ"; case COD: return "COD"
        case COC: return "COC"; case TLM: return "TLM"; case PLM: return "PLM"
        case PLT: return "PLT"; case QCD: return "QCD"; case QCC: return "QCC"
        case RGN: return "RGN"; case POC: return "POC"; case PPM: return "PPM"
        case PPT: return "PPT"; case CRG: return "CRG"; case COM: return "COM"
        case SOT: return "SOT"; case SOD: return "SOD"; case EOC: return "EOC"
        case 0xFF50: return "CAP"; case 0xFF56: return "PRF"; case 0xFF59: return "CPF"
        default: return String(format: "0x%04X", marker)
        }
    }

    // MARK: Parsing

    public static func parse(_ data: Data) -> J2KCodestream {
        data.withUnsafeBytes { raw in
            parse(Array(raw.bindMemory(to: UInt8.self)))
        }
    }

    public static func parse(_ b: [UInt8]) -> J2KCodestream {
        var cs = J2KCodestream()
        cs.length = b.count
        var r = Reader(bytes: b)

        guard r.u16() == SOC else {
            cs.problems.append("The frame does not start with SOC (FF4F) — it is not a JPEG 2000 codestream.")
            return cs
        }

        // Main header: every marker segment up to the first SOT.
        while true {
            guard let marker = r.u16() else {
                cs.problems.append("The codestream ends inside its main header.")
                return cs
            }
            if marker == SOT { r.pos -= 2; break }
            if marker == EOC {
                cs.hasEOC = true
                cs.problems.append("The codestream has no tile-part: EOC follows the main header.")
                return cs
            }
            guard marker >= 0xFF30, let len = r.u16(), len >= 2, r.pos + Int(len) - 2 <= b.count else {
                cs.problems.append(String(format: "Malformed marker segment 0x%04X at byte %d of the main header.",
                                          marker, max(0, r.pos - 2)))
                return cs
            }
            let body = Array(b[r.pos ..< r.pos + Int(len) - 2])
            r.pos += Int(len) - 2
            cs.mainHeaderMarkers.append(marker)
            cs.readMainSegment(marker, body)
        }

        // Tile-parts.
        while r.pos + 2 <= b.count {
            let start = r.pos
            guard let marker = r.u16() else { break }
            if marker == EOC { cs.hasEOC = true; break }
            guard marker == SOT else {
                cs.problems.append(String(format: "Expected SOT or EOC at byte %d, found 0x%04X.", start, marker))
                return cs
            }
            guard let lsot = r.u16(), lsot == 10, let isot = r.u16(), let psot = r.u32(),
                  let tpsot = r.u8(), let tnsot = r.u8() else {
                cs.problems.append("Malformed SOT marker at byte \(start).")
                return cs
            }
            var part = TilePart(tileIndex: Int(isot), length: Int(psot), partIndex: Int(tpsot),
                                partCount: Int(tnsot), offset: start, headerMarkers: [], pocs: [])
            // Tile-part header, up to SOD.
            var sawSOD = false
            while let m = r.u16() {
                if m == SOD { sawSOD = true; break }
                guard let len = r.u16(), len >= 2, r.pos + Int(len) - 2 <= b.count else {
                    cs.problems.append("Malformed marker segment in the header of tile-part \(cs.tileParts.count).")
                    cs.tileParts.append(part)
                    return cs
                }
                let body = Array(b[r.pos ..< r.pos + Int(len) - 2])
                r.pos += Int(len) - 2
                part.headerMarkers.append(m)
                if m == POC { part.pocs += Self.readPOC(body, components: cs.size?.components.count ?? 0) }
            }
            guard sawSOD else {
                cs.problems.append("Tile-part \(cs.tileParts.count) has no SOD marker.")
                cs.tileParts.append(part)
                return cs
            }
            cs.tileParts.append(part)
            if psot == 0 {
                // "To the end of the codestream": only legal for the last
                // tile-part, and then EOC is the last two bytes.
                if b.count >= 2, b[b.count - 2] == 0xFF, b[b.count - 1] == 0xD9 { cs.hasEOC = true }
                break
            }
            let next = start + Int(psot)
            guard next <= b.count else {
                cs.problems.append("Tile-part \(cs.tileParts.count - 1) claims \(psot) bytes but the codestream ends \(next - b.count) bytes short.")
                return cs
            }
            r.pos = next
        }
        if !cs.hasEOC {
            cs.problems.append("The codestream does not end with EOC (FFD9).")
        }
        return cs
    }

    private mutating func readMainSegment(_ marker: UInt16, _ body: [UInt8]) {
        var r = Reader(bytes: body)
        switch marker {
        case Self.SIZ:
            guard let rsiz = r.u16(), let xs = r.u32(), let ys = r.u32(), let xo = r.u32(), let yo = r.u32(),
                  let xt = r.u32(), let yt = r.u32(), let xto = r.u32(), let yto = r.u32(),
                  let csiz = r.u16() else {
                problems.append("The SIZ marker is truncated."); return
            }
            var comps: [Component] = []
            for _ in 0 ..< Int(csiz) {
                guard let s = r.u8(), let xr = r.u8(), let yr = r.u8() else {
                    problems.append("The SIZ marker declares \(csiz) components but describes fewer."); break
                }
                comps.append(Component(ssiz: s, xrsiz: xr, yrsiz: yr))
            }
            size = Size(rsiz: rsiz, xsiz: xs, ysiz: ys, xosiz: xo, yosiz: yo, xtsiz: xt, ytsiz: yt,
                        xtosiz: xto, ytosiz: yto, components: comps)
        case Self.COD:
            guard let scod = r.u8(), let prog = r.u8(), let layers = r.u16(), let mct = r.u8(),
                  let style = Self.readStyle(&r, userPrecincts: scod & 0x01 != 0) else {
                problems.append("The COD marker is truncated."); return
            }
            cod = CodingDefault(scod: scod, progression: prog, layers: layers, mct: mct, style: style)
        case Self.COC:
            let wide = (size?.components.count ?? 0) >= 257
            guard let comp = wide ? r.u16().map(Int.init) : r.u8().map(Int.init), let scoc = r.u8(),
                  let style = Self.readStyle(&r, userPrecincts: scoc & 0x01 != 0) else {
                problems.append("A COC marker is truncated."); return
            }
            cocs.append(CodingComponent(component: comp, scoc: scoc, style: style))
        case Self.QCD:
            guard let s = r.u8() else { problems.append("The QCD marker is truncated."); return }
            qcd = Quantization(component: nil, sqcd: s, stepCount: Self.steps(s, remaining: r.remaining))
        case Self.QCC:
            let wide = (size?.components.count ?? 0) >= 257
            guard let comp = wide ? r.u16().map(Int.init) : r.u8().map(Int.init), let s = r.u8() else {
                problems.append("A QCC marker is truncated."); return
            }
            qccs.append(Quantization(component: comp, sqcd: s, stepCount: Self.steps(s, remaining: r.remaining)))
        case Self.POC:
            mainPOCMarkerCount += 1
            mainPOCs += Self.readPOC(body, components: size?.components.count ?? 0)
        case Self.TLM:
            guard r.u8() != nil, let stlm = r.u8() else { problems.append("The TLM marker is truncated."); return }
            let st = Int((stlm >> 4) & 0x3), sp = (stlm >> 6) & 0x1
            let entry = st + (sp == 1 ? 4 : 2)
            while r.remaining >= entry {
                let tile: Int?
                switch st {
                case 1: tile = r.u8().map(Int.init)
                case 2: tile = r.u16().map(Int.init)
                default: tile = nil
                }
                let len = sp == 1 ? r.u32().map(Int.init) : r.u16().map(Int.init)
                if let len { tlm.append(TilePartLength(tileIndex: tile, length: len)) }
            }
        default:
            break
        }
    }

    private static func readStyle(_ r: inout Reader, userPrecincts: Bool) -> CodingStyle? {
        guard let nl = r.u8(), let xcb = r.u8(), let ycb = r.u8(), let cbs = r.u8(), let t = r.u8() else { return nil }
        var precincts: [UInt8] = []
        if userPrecincts {
            for _ in 0 ... Int(nl) {
                guard let p = r.u8() else { break }
                precincts.append(p)
            }
        }
        return CodingStyle(levels: Int(nl), xcb: xcb, ycb: ycb, codeBlockStyle: cbs, transform: t,
                           precincts: precincts)
    }

    private static func steps(_ sqcd: UInt8, remaining: Int) -> Int {
        switch sqcd & 0x1F {
        case 0: return remaining          // one byte per subband
        case 1: return remaining / 2      // one (the LL) value
        default: return remaining / 2     // two bytes per subband
        }
    }

    private static func readPOC(_ body: [UInt8], components: Int) -> [Progression] {
        let wide = components >= 257
        let entry = wide ? 9 : 7
        var r = Reader(bytes: body)
        var out: [Progression] = []
        while r.remaining >= entry {
            guard let rs = r.u8(),
                  let cs = wide ? r.u16().map(Int.init) : r.u8().map(Int.init),
                  let ly = r.u16(), let re = r.u8(),
                  let ce = wide ? r.u16().map(Int.init) : r.u8().map(Int.init),
                  let p = r.u8() else { break }
            out.append(Progression(rspoc: Int(rs), cspoc: cs, lyepoc: Int(ly), repoc: Int(re),
                                   cepoc: ce == 0 && !wide ? 256 : ce, ppoc: p))
        }
        return out
    }

    /// Big-endian cursor. Every accessor returns nil past the end instead of
    /// trapping — the input is a file somebody else wrote.
    struct Reader {
        let bytes: [UInt8]
        var pos = 0
        var remaining: Int { bytes.count - pos }
        mutating func u8() -> UInt8? {
            guard pos < bytes.count else { return nil }
            defer { pos += 1 }
            return bytes[pos]
        }
        mutating func u16() -> UInt16? {
            guard pos + 2 <= bytes.count else { return nil }
            defer { pos += 2 }
            return UInt16(bytes[pos]) << 8 | UInt16(bytes[pos + 1])
        }
        mutating func u32() -> UInt32? {
            guard pos + 4 <= bytes.count else { return nil }
            defer { pos += 4 }
            return UInt32(bytes[pos]) << 24 | UInt32(bytes[pos + 1]) << 16
                | UInt32(bytes[pos + 2]) << 8 | UInt32(bytes[pos + 3])
        }
    }
}

extension J2KCodestream {
    /// Bytes per tile-part, from SOT Psot (the last one resolved against the
    /// codestream length when its Psot is 0).
    public var tilePartSizes: [Int] {
        tileParts.enumerated().map { i, part in
            if part.length != 0 { return part.length }
            let end = hasEOC ? length - 2 : length
            return max(0, end - part.offset)
        }
    }

    public static func progressionName(_ p: UInt8) -> String {
        switch p {
        case 0: return "LRCP"; case 1: return "RLCP"; case 2: return "RPCL"
        case 3: return "PCRL"; case 4: return "CPRL"
        default: return "progression \(p)"
        }
    }
}
