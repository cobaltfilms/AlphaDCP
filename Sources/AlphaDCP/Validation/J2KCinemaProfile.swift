import Foundation

// MARK: - What a DCI picture frame is allowed to be
//
// ISO/IEC 15444-1 Amd.1 defines two codestream profiles for digital cinema —
// Rsiz 3 (2K) and Rsiz 4 (4K) — and SMPTE ST 429-4 / the DCI specification
// require every frame of a picture track file to conform to one of them.
// This is that profile as a checklist over a parsed `J2KCodestream`.
//
// The values are the standard's (ISO/IEC 15444-1 Amd.1, SMPTE ST 429-4 and
// the DCI specification):
//
//                         2K                    4K
//   Rsiz                  3                     4
//   container             ≤ 2048×1080           ≤ 4096×2160
//   components            3, 12-bit unsigned, no subsampling
//   one tile, no image or tile offset
//   COD                   CPRL, 1 layer, 9-7 irreversible, 32×32 code-blocks,
//                         user precincts 128×128 at the LL band, 256×256 above
//   decomposition levels  ≤ 5                   1 … 6
//   QCD                   scalar expounded; guard bits 1 (2K) / 2 (4K)
//   POC                   none                  one, main header, 2 progressions
//   tile-parts            3 (one per component) 6 (2K part + 4K part per comp.)
//   TLM                   required
//   bytes per frame       ⌊250 Mb/s ÷ 8 ÷ fps⌋  (1 302 083 at 24 fps)
//   bytes per component   ⌊200 Mb/s ÷ 8 ÷ fps⌋  (1 041 666 at 24 fps; for 4K
//                                                the 2K portion of it)

public enum J2KCinemaProfile: String, Sendable, CaseIterable {
    case cinema2K, cinema4K

    public var rsiz: UInt16 { self == .cinema2K ? 3 : 4 }
    public var maxWidth: Int { self == .cinema2K ? 2048 : 4096 }
    public var maxHeight: Int { self == .cinema2K ? 1080 : 2160 }
    public var levels: ClosedRange<Int> { self == .cinema2K ? 0 ... 5 : 1 ... 6 }
    /// The exact number of levels a common commercial validator reports as
    /// required (5 for 2K, 6 for 4K): narrower than the Amd.1 range above,
    /// and checked as its own finding so the two can be told apart.
    public var expectedLevels: Int { self == .cinema2K ? 5 : 6 }
    public var guardBits: Int { self == .cinema2K ? 1 : 2 }
    public var tileParts: Int { self == .cinema2K ? 3 : 6 }
    public var label: String { self == .cinema2K ? "2K Digital Cinema" : "4K Digital Cinema" }

    /// The profile a frame of this size belongs to: anything that does not fit
    /// the 2K container is 4K.
    public static func forImage(width: Int, height: Int) -> J2KCinemaProfile {
        (width > 2048 || height > 1080) ? .cinema4K : .cinema2K
    }

    /// DCI's 250 Mb/s ceiling as a per-frame byte budget.
    public static func maxFrameBytes(fps: Double) -> Int {
        guard fps > 0 else { return 0 }
        return Int((250_000_000.0 / 8.0 / fps).rounded(.down))
    }

    /// DCI's 200 Mb/s per-component ceiling as a per-frame byte budget.
    public static func maxComponentBytes(fps: Double) -> Int {
        guard fps > 0 else { return 0 }
        return Int((200_000_000.0 / 8.0 / fps).rounded(.down))
    }
}

/// One way a frame departs from the cinema profile.
public struct J2KIssue: Sendable, Equatable, Hashable {
    /// Which rule family reports it.
    public enum Family: String, Sendable, CaseIterable {
        case profile, coding, structure, budget
    }
    public var family: Family
    /// Stable key, so the same defect on 170 000 frames is one finding.
    public var key: String
    public var severity: Severity
    public var message: String

    public init(_ family: Family, _ key: String, _ severity: Severity = .error, _ message: String) {
        self.family = family
        self.key = key
        self.severity = severity
        self.message = message
    }
}

extension J2KCinemaProfile {

    /// Checks one parsed frame. `fps` is the rate the byte budget is computed
    /// at; nil skips the budget checks.
    public static func check(_ cs: J2KCodestream, fps: Double?) -> [J2KIssue] {
        var out: [J2KIssue] = []
        for problem in cs.problems {
            out.append(J2KIssue(.structure, "malformed", .error, problem))
        }
        guard let siz = cs.size else {
            out.append(J2KIssue(.structure, "no-siz", .error, "The codestream has no SIZ marker."))
            return out
        }
        let profile = forImage(width: siz.width, height: siz.height)

        // ---- Profile: Rsiz, geometry, components -------------------------
        if siz.rsiz & 0x7FFF != 3 && siz.rsiz & 0x7FFF != 4 {
            out.append(J2KIssue(.profile, "rsiz", .error, String(format:
                "Rsiz is 0x%04X — neither 3 (2K Digital Cinema) nor 4 (4K Digital Cinema).", siz.rsiz)))
        } else if siz.rsiz & 0x7FFF != profile.rsiz {
            out.append(J2KIssue(.profile, "rsiz-size", .error,
                "Rsiz says \(siz.rsiz == 3 ? "2K" : "4K") Digital Cinema but the image is \(siz.width)×\(siz.height), which is \(profile == .cinema2K ? "2K" : "4K")."))
        }
        if siz.width > profile.maxWidth || siz.height > profile.maxHeight {
            out.append(J2KIssue(.profile, "image-size", .error,
                "The image is \(siz.width)×\(siz.height), larger than the 4096×2160 container."))
        }
        if siz.xosiz != 0 || siz.yosiz != 0 {
            out.append(J2KIssue(.profile, "image-origin", .error,
                "The image has an origin offset (\(siz.xosiz), \(siz.yosiz)); the cinema profiles require (0, 0)."))
        }
        if siz.tilesAcross != 1 || siz.tilesDown != 1 || siz.xtosiz != 0 || siz.ytosiz != 0 {
            out.append(J2KIssue(.profile, "tiles", .error,
                "The image is cut into \(siz.tilesAcross)×\(siz.tilesDown) tiles; the cinema profiles require a single tile covering the image."))
        }
        if siz.components.count != 3 {
            out.append(J2KIssue(.profile, "components", .error,
                "The codestream has \(siz.components.count) components; the cinema profiles require 3 (X′Y′Z′)."))
        }
        let depths = Set(siz.components.map(\.bitDepth))
        if depths != [12] || siz.components.contains(where: \.isSigned) {
            out.append(J2KIssue(.profile, "bit-depth", .error,
                "Components are \(depths.sorted().map { "\($0)-bit" }.joined(separator: "/"))\(siz.components.contains(where: \.isSigned) ? " signed" : ""); the cinema profiles require 12-bit unsigned."))
        }
        if siz.components.contains(where: { $0.xrsiz != 1 || $0.yrsiz != 1 }) {
            out.append(J2KIssue(.profile, "subsampling", .error,
                "Components are subsampled; the cinema profiles require 4:4:4 (XRsiz = YRsiz = 1)."))
        }

        // ---- Coding style ------------------------------------------------
        if let cod = cs.cod {
            if cod.progression != 4 {
                out.append(J2KIssue(.coding, "progression", .error,
                    "Progression order is \(J2KCodestream.progressionName(cod.progression)); the cinema profiles require CPRL."))
            }
            if cod.layers != 1 {
                out.append(J2KIssue(.coding, "layers", .error,
                    "The codestream has \(cod.layers) quality layers; the cinema profiles allow exactly 1."))
            }
            if cod.mct > 1 {
                out.append(J2KIssue(.coding, "mct", .error,
                    "Multiple component transform is \(cod.mct); only 0 or 1 is defined."))
            }
            if !cod.userDefinedPrecincts {
                out.append(J2KIssue(.coding, "precincts-default", .error,
                    "COD does not define precincts; the cinema profiles require user-defined precincts."))
            }
            if cod.usesSOP || cod.usesEPH {
                out.append(J2KIssue(.coding, "sop-eph", .info,
                    "The codestream carries \([cod.usesSOP ? "SOP" : nil, cod.usesEPH ? "EPH" : nil].compactMap { $0 }.joined(separator: " and ")) error-resilience markers. Legal, but they spend bytes of the frame budget."))
            }
            out += checkStyle(cod.style, profile: profile, where: "COD")
        } else {
            out.append(J2KIssue(.coding, "no-cod", .error, "The main header has no COD marker."))
        }
        for coc in cs.cocs {
            out += checkStyle(coc.style, profile: profile, where: "COC for component \(coc.component)")
            if let cod = cs.cod, coc.style.levels != cod.style.levels {
                out.append(J2KIssue(.coding, "levels-coc", .error,
                    "COC gives component \(coc.component) \(coc.style.levels) decomposition levels where COD gives \(cod.style.levels); all components must use the same number."))
            }
        }

        // ---- Quantisation ------------------------------------------------
        if let qcd = cs.qcd {
            out += checkQuantization(qcd, profile: profile, where: "QCD")
        } else {
            out.append(J2KIssue(.coding, "no-qcd", .error, "The main header has no QCD marker."))
        }
        for qcc in cs.qccs {
            out += checkQuantization(qcc, profile: profile, where: "QCC for component \(qcc.component ?? 0)")
        }

        // ---- Structure: forbidden markers, POC, tile-parts, TLM ------------
        let main = Set(cs.mainHeaderMarkers)
        for (marker, why) in [(J2KCodestream.RGN, "region of interest"),
                              (J2KCodestream.PPM, "packed packet headers"),
                              (J2KCodestream.PLM, "packet lengths in the main header")]
        where main.contains(marker) {
            out.append(J2KIssue(.structure, "marker-\(J2KCodestream.name(marker))", .error,
                "The main header carries \(J2KCodestream.name(marker)) (\(why)), which the cinema profiles do not allow."))
        }
        for part in cs.tileParts {
            let hdr = Set(part.headerMarkers)
            let codingInTile = [J2KCodestream.COD, J2KCodestream.COC, J2KCodestream.QCD, J2KCodestream.QCC]
                .filter(hdr.contains)
            if !codingInTile.isEmpty {
                out.append(J2KIssue(.structure, "tile-coding-markers", .error,
                    "\(codingInTile.map(J2KCodestream.name).joined(separator: ", ")) in a tile-part header; the cinema profiles allow coding and quantisation markers only in the main header."))
            }
            if hdr.contains(J2KCodestream.PPT) || hdr.contains(J2KCodestream.RGN) {
                out.append(J2KIssue(.structure, "tile-forbidden-markers", .error,
                    "A tile-part header carries \(hdr.contains(J2KCodestream.PPT) ? "PPT" : "RGN"), which the cinema profiles do not allow."))
            }
            if hdr.contains(J2KCodestream.POC) {
                out.append(J2KIssue(.structure, "poc-tile", .error,
                    "A POC marker sits in a tile-part header; the 4K profile puts it in the main header and the 2K profile allows none."))
            }
        }

        switch profile {
        case .cinema2K:
            if cs.mainPOCMarkerCount > 0 {
                out.append(J2KIssue(.structure, "poc-2k", .error,
                    "The main header carries a POC marker; the 2K profile allows none."))
            }
        case .cinema4K:
            out += checkPOC4K(cs)
        }

        let tp = cs.tileParts
        if !tp.isEmpty || cs.problems.isEmpty {
            if tp.count != profile.tileParts {
                out.append(J2KIssue(.structure, "tile-part-count", .error,
                    "The frame has \(tp.count) tile-part\(tp.count == 1 ? "" : "s"); the \(profile == .cinema2K ? "2K" : "4K") profile requires \(profile.tileParts)."))
            }
            for (i, part) in tp.enumerated() {
                if part.tileIndex != 0 || part.partIndex != i
                    || (part.partCount != 0 && part.partCount != tp.count) {
                    out.append(J2KIssue(.structure, "tile-part-index", .error,
                        "Tile-part \(i) is numbered tile \(part.tileIndex), part \(part.partIndex) of \(part.partCount); expected tile 0, part \(i) of \(tp.count)."))
                    break
                }
            }
        }
        if !main.contains(J2KCodestream.TLM) {
            out.append(J2KIssue(.structure, "tlm-missing", .error,
                "The main header has no TLM marker; the cinema profiles require tile-part lengths in the main header."))
        } else {
            let sizes = cs.tilePartSizes
            if cs.tlm.count != tp.count || zip(cs.tlm, sizes).contains(where: { $0.0.length != $0.1 }) {
                out.append(J2KIssue(.structure, "tlm-mismatch", .error,
                    "TLM lists \(cs.tlm.count) tile-part length\(cs.tlm.count == 1 ? "" : "s") (\(cs.tlm.map { String($0.length) }.joined(separator: ", "))) but the tile-parts are \(sizes.map(String.init).joined(separator: ", ")) bytes."))
            }
        }

        // ---- Byte budget ---------------------------------------------------
        if let fps, fps > 0 {
            let limit = maxFrameBytes(fps: fps)
            if cs.length > limit {
                out.append(J2KIssue(.budget, "frame-bytes", .error,
                    "The frame is \(cs.length) bytes; at \(formatRate(fps)) fps the 250 Mb/s ceiling allows \(limit)."))
            }
            // One tile-part per component (2K), or the 2K-resolution part of
            // each component (4K: tile-parts 0–2, before the POC switches to
            // the full-resolution progression).
            let compLimit = maxComponentBytes(fps: fps)
            let sizes = cs.tilePartSizes
            if sizes.count >= 3 {
                for c in 0 ..< 3 where sizes[c] > compLimit {
                    out.append(J2KIssue(.budget, "component-bytes", .error,
                        "Component \(c)\(profile == .cinema4K ? " (2K portion)" : "") is \(sizes[c]) bytes; at \(formatRate(fps)) fps the 200 Mb/s per-component ceiling allows \(compLimit)."))
                }
            }
        }
        return out
    }

    private static func checkStyle(_ s: J2KCodestream.CodingStyle, profile: J2KCinemaProfile,
                                   where place: String) -> [J2KIssue] {
        var out: [J2KIssue] = []
        if !profile.levels.contains(s.levels) {
            out.append(J2KIssue(.coding, "levels", .error,
                "\(place) has \(s.levels) decomposition levels; the \(profile == .cinema2K ? "2K" : "4K") profile allows \(profile.levels.lowerBound)–\(profile.levels.upperBound)."))
        } else if s.levels != profile.expectedLevels {
            // Within the profile, yet not what easyDCP's compression check
            // accepts: it wants exactly 5 (2K) or 6 (4K), a narrower rule than
            // the Amd.1 range above, which it also applies.
            out.append(J2KIssue(.coding, "levels-exact", .error,
                "\(place) has \(s.levels) decomposition levels; easyDCP expects exactly \(profile.expectedLevels) for the \(profile == .cinema2K ? "2K" : "4K") profile."))
        }
        if s.codeBlockWidth != 32 || s.codeBlockHeight != 32 {
            out.append(J2KIssue(.coding, "code-block-size", .error,
                "\(place) uses \(s.codeBlockWidth)×\(s.codeBlockHeight) code-blocks; the cinema profiles require 32×32."))
        }
        // Bypass, termination on each pass, predictive termination and
        // segmentation symbols are excluded outright; the remaining two mode
        // switches (context reset, vertically causal) are unusual in cinema
        // but not named by the profile.
        let forbidden: [(UInt8, String)] = [(0x01, "selective arithmetic coding bypass"),
                                            (0x04, "termination on each coding pass"),
                                            (0x10, "predictable termination"),
                                            (0x20, "segmentation symbols")]
        let used = forbidden.filter { s.codeBlockStyle & $0.0 != 0 }.map(\.1)
        if !used.isEmpty {
            out.append(J2KIssue(.coding, "code-block-style", .error,
                "\(place) enables \(used.joined(separator: ", ")); the cinema profiles do not allow \(used.count == 1 ? "it" : "them")."))
        } else if s.codeBlockStyle != 0 {
            out.append(J2KIssue(.coding, "code-block-style-unusual", .warning, String(format:
                "%@ sets code-block style 0x%02X (context reset / vertically causal). Not excluded by the profile, but no cinema encoder writes it.", place, s.codeBlockStyle)))
        }
        if s.transform != 0 {
            out.append(J2KIssue(.coding, "wavelet", .error,
                "\(place) uses the 5-3 reversible wavelet; the cinema profiles require the 9-7 irreversible wavelet."))
        }
        if !s.precincts.isEmpty {
            let expected = (0 ... s.levels).map { $0 == 0 ? UInt8(0x77) : UInt8(0x88) }
            if s.precincts != expected {
                let shown = s.precincts.map { "\(1 << Int($0 & 0x0F))×\(1 << Int($0 >> 4))" }
                out.append(J2KIssue(.coding, "precincts", .error,
                    "\(place) defines precincts \(shown.joined(separator: ", ")) (LL first); the cinema profiles require 128×128 for the LL band and 256×256 for every other resolution."))
            }
        }
        return out
    }

    private static func checkQuantization(_ q: J2KCodestream.Quantization, profile: J2KCinemaProfile,
                                          where place: String) -> [J2KIssue] {
        var out: [J2KIssue] = []
        if q.style != 2 {
            out.append(J2KIssue(.coding, "quantization", .error,
                "\(place) uses \(q.style == 0 ? "no quantisation" : "scalar derived quantisation"); the 9-7 cinema profiles require scalar expounded."))
        }
        if q.guardBits != profile.guardBits {
            out.append(J2KIssue(.coding, "guard-bits", .error,
                "\(place) declares \(q.guardBits) guard bit\(q.guardBits == 1 ? "" : "s"); the \(profile == .cinema2K ? "2K" : "4K") profile requires \(profile.guardBits)."))
        }
        return out
    }

    private static func checkPOC4K(_ cs: J2KCodestream) -> [J2KIssue] {
        guard cs.mainPOCMarkerCount == 1 else {
            return [J2KIssue(.structure, "poc-4k", .error, cs.mainPOCMarkerCount == 0
                ? "The main header has no POC marker; the 4K profile requires one, separating the 2K and 4K parts of each component."
                : "The main header carries \(cs.mainPOCMarkerCount) POC markers; the 4K profile requires exactly one.")]
        }
        let nl = cs.cod?.style.levels ?? 6
        let expected = [
            J2KCodestream.Progression(rspoc: 0, cspoc: 0, lyepoc: 1, repoc: nl, cepoc: 3, ppoc: 4),
            J2KCodestream.Progression(rspoc: nl, cspoc: 0, lyepoc: 1, repoc: nl + 1, cepoc: 3, ppoc: 4),
        ]
        guard cs.mainPOCs != expected else { return [] }
        let shown = cs.mainPOCs.map {
            "(RS \($0.rspoc), CS \($0.cspoc), LYE \($0.lyepoc), RE \($0.repoc), CE \($0.cepoc), \(J2KCodestream.progressionName($0.ppoc)))"
        }
        return [J2KIssue(.structure, "poc-4k-values", .error,
            "The POC marker defines \(shown.joined(separator: " ")); the 4K profile requires (RS 0, CS 0, LYE 1, RE \(nl), CE 3, CPRL) then (RS \(nl), CS 0, LYE 1, RE \(nl + 1), CE 3, CPRL).")]
    }

    static func formatRate(_ fps: Double) -> String {
        fps == fps.rounded() ? String(Int(fps)) : String(format: "%.3f", fps)
    }
}
