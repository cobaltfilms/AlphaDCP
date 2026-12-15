import Foundation

// MARK: - Picture MXF header: operational pattern, wrapping, descriptors
//
// What a picture track file's MXF header must say before a single frame is
// decoded: operational pattern (ST 429-3 §6.2, §7), essence container and
// frame wrapping (ST 429-4 §7.1, §7.3.1 Table 2; ST 422), Picture Essence
// Coding (§7.3.2 Table 3), the descriptor and JPEG 2000 sub-descriptor
// (§7.5, Tables 4 and 5), rates and formats (ST 429-2 §8.3, Table 1) and the
// essence element key (ST 429-4 §7.2 Table 1). Each rule names its clause.
// The header is in clear even when the essence is encrypted, so these run on
// every package — the codestream rules (`PictureRules`) need the key, these
// do not.
//
// Severities are aligned with what a common commercial validator reports, so
// the two reports can be read side by side. Where that validator is narrower
// than the standard — the descriptor sample rate — the finding says so in its
// detail rather than pretending the standard forbids it. The frame rate is
// judged against the standard the package is built to, SMPTE ST 429-2, by
// MXF-PIC-FORMAT. DCI-MXF-PIC-RATE only notes, for the record, a rate the
// DCI specification does not name: it was a warning limited to {24, 48}, and
// it flagged every conformant 25 fps package while that validator itself
// reports nothing for one (GitHub issue cobaltfilms/AlphaDCP#41).

enum PictureDescriptorRules {
    static var all: [ValidationRule] {
        [
            HeaderRead(),
            Rule(id: "MXF-PIC-OP", name: "Picture track file is OP-Atom",
                 clause: "SMPTE ST 429-3 §6.2, §7", severity: .error, check: operationalPattern),
            Rule(id: "MXF-PIC-CONTAINER", name: "Picture essence container label is JPEG 2000",
                 clause: "SMPTE ST 429-4 §7.3.1 Table 2; ST 429-3 §7", severity: .error, check: container),
            Rule(id: "MXF-PIC-WRAP", name: "Picture is frame-wrapped",
                 clause: "SMPTE ST 429-4 §7.1; ST 422 Table 2", severity: .error, check: wrapping),
            Rule(id: "MXF-PIC-CODING", name: "Picture Essence Coding names the 2K or 4K profile",
                 clause: "SMPTE ST 429-4 §7.3.2 Table 3", severity: .warning, needsDescriptor: true, check: coding),
            Rule(id: "MXF-PIC-RSIZ", name: "Rsiz of the JPEG 2000 sub-descriptor matches the container",
                 clause: "SMPTE ST 429-4 §7.5.3 Table 5", severity: .warning, needsDescriptor: true, check: rsiz),
            Rule(id: "MXF-PIC-SIZE", name: "Picture sizes within the container maximum",
                 clause: "SMPTE ST 429-4 §7.5.2 Table 4, §7.5.3 Table 5", severity: .error, needsDescriptor: true, check: sizes),
            Rule(id: "MXF-PIC-DESC-PRESENT", name: "Picture descriptor properties present",
                 clause: "SMPTE ST 429-4 §7.5.1, Tables 4 and 5", severity: .warning, needsDescriptor: true, check: present),
            Rule(id: "MXF-PIC-ORIGIN", name: "Sub-descriptor image and tile offsets are zero",
                 clause: "SMPTE ST 429-4 §7.5.3 Table 5", severity: .warning, needsDescriptor: true, check: origin),
            Rule(id: "MXF-PIC-CSIZ", name: "Sub-descriptor declares three components",
                 clause: "SMPTE ST 429-4 §7.5.3 Table 5", severity: .warning, needsDescriptor: true, check: csiz),
            Rule(id: "MXF-PIC-LAYOUT", name: "Picture is a full frame (FrameLayout 0)",
                 clause: "SMPTE ST 429-4 §7.5.2 Table 4", severity: .warning, needsDescriptor: true, check: layout),
            Rule(id: "MXF-PIC-RANGE", name: "RGBA descriptor with a 12-bit component range",
                 clause: "SMPTE ST 429-4 §7.5.1, §7.5.2 Table 4", severity: .warning, needsDescriptor: true, check: range),
            Rule(id: "DCI-MXF-PIC-RATE", name: "Frame rate is one the DCI specification names (24 fps; 48 fps in 2K)",
                 clause: "DCI DCSS v1.5 §3.1.4.2", severity: .info, needsDescriptor: true, check: sampleRate),
            Rule(id: "MXF-PIC-EDIT-RATE", name: "Edit rate matches the frame rate",
                 clause: "SMPTE ST 429-2 §8.3", severity: .error, needsDescriptor: true, check: editRate),
            Rule(id: "MXF-PIC-FORMAT", name: "Picture size and frame rate are an ST 429-2 format",
                 clause: "SMPTE ST 429-2 §8.3 Table 1", severity: .warning, needsDescriptor: true, check: format),
            Rule(id: "MXF-PIC-FILL", name: "Picture fills the width or the height of its container",
                 clause: "SMPTE ST 429-2 §8.3", severity: .error, needsDescriptor: true, check: fill),
            Rule(id: "MXF-PIC-EEKEY", name: "Picture essence element key",
                 clause: "SMPTE ST 429-4 §7.2 Table 1", severity: .error, check: elementKey),
            CPLRate(),
        ]
    }

    typealias Fact = PackageContext.PictureDescriptorFact
    typealias Issue = (severity: Severity, message: String, detail: String?)

    // MARK: Shared vocabulary

    /// The container the last byte of the Picture Essence Coding label names
    /// (ST 429-4 Table 3), and its maximum size (Tables 4 and 5).
    enum Container: Equatable {
        case twoK, fourK, unknown
        var maxSize: (w: Int, h: Int)? {
            switch self {
            case .twoK: return (2048, 1080)
            case .fourK: return (4096, 2160)
            case .unknown: return nil
            }
        }
        var label: String { self == .twoK ? "2K" : self == .fourK ? "4K" : "unknown" }
    }

    static func hex(_ ul: [UInt8]) -> String {
        stride(from: 0, to: ul.count, by: 4).map { i in
            ul[i ..< min(i + 4, ul.count)].map { String(format: "%02x", $0) }.joined()
        }.joined(separator: ".")
    }

    static func byte(_ b: UInt8) -> String { String(format: "%02Xh", b) }

    /// 06.0E.2B.34.04.01.01.xx — a SMPTE label, version byte ignored.
    static func isLabel(_ ul: [UInt8]) -> Bool {
        ul.count == 16 && Array(ul[0 ... 6]) == [0x06, 0x0E, 0x2B, 0x34, 0x04, 0x01, 0x01]
    }

    /// 06.0E.2B.34.04.01.01.xx.0D.01.03.01.02.0C.ww.00 — JPEG 2000 essence
    /// container (ST 422), any wrapping.
    static func isJ2KContainer(_ ul: [UInt8]) -> Bool {
        isLabel(ul) && Array(ul[8 ... 13]) == [0x0D, 0x01, 0x03, 0x01, 0x02, 0x0C] && ul[15] == 0x00
    }

    static func descriptor(_ f: Fact) -> MXFHeaderDump.MetadataSet? { f.dump?.pictureDescriptor }
    static func sub(_ f: Fact) -> MXFHeaderDump.MetadataSet? { f.dump?.jpeg2000SubDescriptor }

    static func container(of f: Fact) -> Container {
        guard let ul = f.dump?.ulField(descriptor(f), "PictureEssenceCoding") else { return .unknown }
        switch ul[15] {
        case 0x03: return .twoK
        case 0x04: return .fourK
        default: return .unknown
        }
    }

    static func size(_ f: Fact) -> (w: Int, h: Int)? {
        guard let d = f.dump, let w = d.int(descriptor(f), "StoredWidth"),
              let h = d.int(descriptor(f), "StoredHeight") else { return nil }
        return (w, h)
    }

    static func sampleRate(of f: Fact) -> MXFHeaderDump.Rational? {
        f.dump?.rational(descriptor(f), "SampleRate")
    }

    // MARK: The rules

    /// A file whose header could not be read was NOT checked; the report has
    /// to say so rather than let the rules below pass on nothing.
    struct HeaderRead: ValidationRule {
        let id = "MXF-PIC-NOT-CHECKED"
        let clause = "SMPTE ST 429-4"
        let name = "Every picture track file's MXF header was read"
        let scope = RuleScope.essence
        let severity = Severity.info

        func applies(to ctx: PackageContext) -> Bool { !ctx.pictureDescriptorFacts.isEmpty }

        func check(_ ctx: PackageContext) -> [Finding] {
            ctx.pictureDescriptorFacts.compactMap { f in
                if let why = f.unreadable {
                    return Finding(ruleID: id, clause: clause, severity: .info,
                                   message: "\(f.relativePath): its MXF header could not be read, so the picture descriptor was NOT checked.",
                                   detail: why + ".", assetPath: f.relativePath)
                }
                if let d = f.dump, d.pictureDescriptor == nil {
                    let why = d.notASDCP
                        ? "asdcp-info does not recognise it as an AS-DCP picture file and printed only the partition pack"
                        : "no picture descriptor was printed"
                    return Finding(ruleID: id, clause: clause, severity: .info,
                                   message: "\(f.relativePath): only the operational pattern and essence container could be checked; the picture descriptor was NOT.",
                                   detail: why + ".", assetPath: f.relativePath)
                }
                return nil
            }
        }
    }

    /// One header check over every picture track file.
    struct Rule: ValidationRule {
        let id: String
        let name: String
        let clause: String
        let scope = RuleScope.essence
        let severity: Severity
        /// Runs only where the picture descriptor was printed — every check
        /// of its properties would otherwise report them all as missing.
        var needsDescriptor = false
        let check: @Sendable (Fact) -> [Issue]

        init(id: String, name: String, clause: String, severity: Severity,
             needsDescriptor: Bool = false, check: @escaping @Sendable (Fact) -> [Issue]) {
            self.id = id; self.name = name; self.clause = clause
            self.severity = severity; self.needsDescriptor = needsDescriptor; self.check = check
        }

        private func eligible(_ f: Fact) -> Bool {
            guard f.dump != nil else { return false }
            return !needsDescriptor || f.dump?.pictureDescriptor != nil
        }

        func applies(to ctx: PackageContext) -> Bool { ctx.pictureDescriptorFacts.contains(where: eligible) }

        func check(_ ctx: PackageContext) -> [Finding] {
            ctx.pictureDescriptorFacts.filter(eligible).flatMap { f in
                check(f).map {
                    Finding(ruleID: id, clause: clause, severity: $0.severity,
                            message: "\(f.relativePath): \($0.message)", detail: $0.detail,
                            assetPath: f.relativePath)
                }
            }
        }
    }

    // MARK: Operational pattern, container, wrapping

    @Sendable static func operationalPattern(_ f: Fact) -> [Issue] {
        guard let d = f.dump else { return [] }
        let labels = (d.partitionPacks + [d.preface].compactMap { $0 })
            .compactMap { $0.fields["OperationalPattern"] }
        let uls = labels.compactMap(MXFHeaderDump.ul)
        guard !uls.isEmpty else {
            return [(.error, "the header carries no operational pattern label.",
                     "A picture track file shall be an OP-Atom MXF (SMPTE ST 429-3 §6.2, §7).")]
        }
        func isOPAtom(_ ul: [UInt8]) -> Bool {
            isLabel(ul) && Array(ul[8 ... 15]) == [0x0D, 0x01, 0x02, 0x01, 0x10, 0x00, 0x00, 0x00]
        }
        let bad = uls.filter { !isOPAtom($0) }
        guard let first = bad.first else { return [] }
        let isOP1a = isLabel(first) && Array(first[8 ... 13]) == [0x0D, 0x01, 0x02, 0x01, 0x01, 0x01]
        let distinct = Array(Set(uls.map(hex))).sorted()
        return [(.error, "the operational pattern is \(isOP1a ? "OP1a" : hex(first)), not OP-Atom.",
                 "A picture track file shall be an OP-Atom MXF (SMPTE ST 429-3 §6.2, §7). Label\(distinct.count > 1 ? "s" : "") read: \(distinct.joined(separator: ", ")).")]
    }

    /// The label the file declares for its picture: the File Descriptor's,
    /// or — when asdcp-info printed only the partition pack — the partition
    /// pack's list.
    static func containerLabels(_ f: Fact) -> (labels: [[UInt8]], fromDescriptor: Bool)? {
        guard let d = f.dump else { return nil }
        if let desc = d.pictureDescriptor {
            return (desc.fields["EssenceContainer"].flatMap(MXFHeaderDump.ul).map { [$0] } ?? [], true)
        }
        let listed = d.partitionPacks.flatMap { $0.lists["EssenceContainers"] ?? [] }
            .compactMap(MXFHeaderDump.ul)
        return (listed, false)
    }

    @Sendable static func container(_ f: Fact) -> [Issue] {
        guard let (labels, fromDescriptor) = containerLabels(f) else { return [] }
        if labels.isEmpty {
            return [(.error, fromDescriptor
                        ? "the File Descriptor carries no essence container label."
                        : "the partition pack lists no essence container.",
                     "SMPTE ST 429-3 §7 requires the essence container label in the File Descriptor.")]
        }
        // Without a descriptor the list also names the generic and encryption
        // containers; one J2K label among them is what counts.
        if labels.contains(where: { isJ2KContainer($0) && [0x01, 0x06].contains($0[14]) }) { return [] }
        let shown = fromDescriptor ? hex(labels[0]) : labels.map(hex).joined(separator: ", ")
        return [(.error, "the essence container label \(shown) is not a JPEG 2000 picture label.",
                 "SMPTE ST 429-4 Table 2 expects 06.0E.2B.34.04.01.01.xx.0D.01.03.01.02.0C.01.00.")]
    }

    @Sendable static func wrapping(_ f: Fact) -> [Issue] {
        guard let (labels, _) = containerLabels(f),
              let ul = labels.first(where: isJ2KContainer) else { return [] }
        let w = ul[14]
        guard w != 0x01 else { return [] }
        let kind: String
        switch w {
        case 0x02: kind = "clip-wrapped (Cn)"
        case 0x06: kind = "progressive frame P1"
        default: kind = "other"
        }
        return [(.error, "the picture is not wrapped as one FU frame per KLV element (essence container label byte 15 is \(byte(w)): \(kind)).",
                 "SMPTE ST 429-4 §7.1 requires frame-based wrapping; Table 2 sets byte 15 to 01h.")]
    }

    // MARK: Descriptor

    @Sendable static func coding(_ f: Fact) -> [Issue] {
        guard let raw = descriptor(f)?.fields["PictureEssenceCoding"] else {
            return [(.error, "the picture descriptor has no Picture Essence Coding label.",
                     "SMPTE ST 429-4 Table 3. Container size checks that depend on it were skipped.")]
        }
        guard let ul = MXFHeaderDump.ul(raw) else {
            return [(.error, "the Picture Essence Coding label \(raw) could not be read.", nil)]
        }
        guard ul[15] != 0x03, ul[15] != 0x04 else { return [] }
        return [(.warning, "the Picture Essence Coding label ends in \(byte(ul[15])), neither 03h (2K) nor 04h (4K).",
                 "SMPTE ST 429-4 Table 3. Container size checks that depend on it were skipped.")]
    }

    @Sendable static func rsiz(_ f: Fact) -> [Issue] {
        guard let d = f.dump, let r = d.int(sub(f), "Rsize") else { return [] }
        guard r == 3 || r == 4 else {
            return [(.warning, "Rsiz in the picture sub-descriptor is \(String(format: "0x%04X", r)), neither 03h (2K) nor 04h (4K).",
                     "SMPTE ST 429-4 §7.5.3 Table 5.")]
        }
        let ct = container(of: f)
        let says = r == 3 ? "2K" : "4K"
        if (ct == .twoK && r == 3) || (ct == .fourK && r == 4) { return [] }
        let other = ct == .unknown ? "an unknown profile" : ct.label
        return [(.warning, "Rsiz says \(says) Digital Cinema but the Picture Essence Coding label says \(other).",
                 "SMPTE ST 429-4 Tables 3 and 5: the sub-descriptor and the coding label must name the same profile.")]
    }

    @Sendable static func sizes(_ f: Fact) -> [Issue] {
        guard let d = f.dump, let max = container(of: f).maxSize else { return [] }
        let ct = container(of: f).label
        let checks: [(String, MXFHeaderDump.MetadataSet?, String, Int)] = [
            ("Xsiz", sub(f), "Xsize", max.w), ("Ysiz", sub(f), "Ysize", max.h),
            ("XTsiz", sub(f), "XTsize", max.w), ("YTsiz", sub(f), "YTsize", max.h),
            ("StoredWidth", descriptor(f), "StoredWidth", max.w), ("StoredHeight", descriptor(f), "StoredHeight", max.h),
        ]
        return checks.compactMap { label, set, key, limit in
            guard let v = d.int(set, key), v > limit else { return nil }
            return (.error, "\(label) is \(v), larger than the \(ct) container maximum of \(limit).",
                    "SMPTE ST 429-4 Tables 4 and 5.")
        }
    }

    @Sendable static func present(_ f: Fact) -> [Issue] {
        guard let desc = descriptor(f) else { return [] }
        var out: [Issue] = []
        for key in ["LinkedTrackID", "FrameLayout", "StoredWidth", "StoredHeight", "AspectRatio",
                    "ComponentMaxRef", "ComponentMinRef"] where desc.fields[key] == nil {
            out.append((.warning, "the picture descriptor has no \(key).", "SMPTE ST 429-4 Table 4."))
        }
        if desc.fields["SampleRate"] == nil {
            out.append((.error, "the picture descriptor has no SampleRate.",
                        "Without it the frame rate of the file is unknown. SMPTE ST 429-4 Table 4."))
        }
        guard let s = sub(f) else {
            out.append((.warning, "the picture descriptor has no JPEG 2000 sub-descriptor.",
                        "SMPTE ST 429-4 §7.5.1 requires a JPEG 2000 Picture Sub-Descriptor."))
            return out
        }
        let names = [("Rsize", "Rsiz"), ("Xsize", "Xsiz"), ("Ysize", "Ysiz"), ("XOsize", "XOsiz"),
                     ("YOsize", "YOsiz"), ("XTsize", "XTsiz"), ("YTsize", "YTsiz"),
                     ("XTOsize", "XTOsiz"), ("YTOsize", "YTOsiz"), ("Csize", "Csiz")]
        for (key, label) in names where s.fields[key] == nil {
            out.append((.warning, "the JPEG 2000 sub-descriptor has no \(label).", "SMPTE ST 429-4 Table 5."))
        }
        return out
    }

    @Sendable static func origin(_ f: Fact) -> [Issue] {
        guard let d = f.dump else { return [] }
        return [("XOsize", "XOsiz"), ("YOsize", "YOsiz"), ("XTOsize", "XTOsiz"), ("YTOsize", "YTOsiz")]
            .compactMap { key, label in
                guard let v = d.int(sub(f), key), v != 0 else { return nil }
                return (.warning, "\(label) in the picture sub-descriptor is \(v); it shall be 0.",
                        "SMPTE ST 429-4 §7.5.3 Table 5.")
            }
    }

    @Sendable static func csiz(_ f: Fact) -> [Issue] {
        guard let n = f.dump?.int(sub(f), "Csize"), n != 3 else { return [] }
        return [(.warning, "the JPEG 2000 sub-descriptor declares \(n) components; a DCP picture has 3 (X, Y, Z).",
                 "SMPTE ST 429-4 §7.5.3 Table 5.")]
    }

    @Sendable static func layout(_ f: Fact) -> [Issue] {
        guard let n = f.dump?.int(descriptor(f), "FrameLayout"), n != 0 else { return [] }
        return [(.warning, "FrameLayout is \(n); a DCP picture is a full frame (0).", "SMPTE ST 429-4 Table 4.")]
    }

    @Sendable static func range(_ f: Fact) -> [Issue] {
        guard let d = f.dump, let desc = descriptor(f) else { return [] }
        guard desc.name == "RGBAEssenceDescriptor" else {
            return [(.warning, "the picture descriptor is a \(desc.name), not an RGBA descriptor.",
                     "SMPTE ST 429-4 §7.5.1.")]
        }
        var out: [Issue] = []
        if let v = d.int(desc, "ComponentMaxRef"), v != 4095 {
            out.append((.warning, "ComponentMaxRef is \(v), not 4095 (12-bit).", "SMPTE ST 429-4 Table 4."))
        }
        if let v = d.int(desc, "ComponentMinRef"), v != 0 {
            out.append((.warning, "ComponentMinRef is \(v), not 0.", "SMPTE ST 429-4 Table 4."))
        }
        return out
    }

    // MARK: Rates and formats

    /// ST 429-2 §8.3 Table 1: the frame rates each container allows.
    static func standardRates(_ ct: Container, stereoscopic: Bool) -> [Int] {
        if stereoscopic { return ct == .twoK ? [48] : [] }
        return ct == .twoK ? [24, 25, 30, 48, 50, 60] : ct == .fourK ? [24, 25, 30] : []
    }

    /// DCI DCSS v1.5 §3.1.4.2: 24.000 Hz, and 48.000 Hz for 2K only. A
    /// stereoscopic 2K file is 48 (24 per eye), the one rate ST 429-2 gives it.
    static func dciRates(_ ct: Container, stereoscopic: Bool) -> [Int] {
        if stereoscopic { return ct == .twoK ? [48] : [] }
        return ct == .twoK ? [24, 48] : ct == .fourK ? [24] : []
    }

    /// A note, never a defect: SMPTE ST 429-2 §8.3 Table 1 (and ST 429-4
    /// Table 4) allow 25, 30, 50 and 60 fps, servers play them, and a SMPTE
    /// package is not measured against the DCI subset unless a delivery spec
    /// asks for it. Only a rate ST 429-2 allows for this container is noted:
    /// one it does not allow is MXF-PIC-FORMAT's warning, not a second finding.
    @Sendable static func sampleRate(_ f: Fact) -> [Issue] {
        let ct = container(of: f)
        guard ct != .unknown, let r = sampleRate(of: f), r.isValid else { return [] }
        let stereo = f.isStereoscopic
        func listed(_ rates: [Int]) -> Bool { rates.contains { MXFHeaderDump.Rational($0, 1).same(as: r) } }
        let allowed = standardRates(ct, stereoscopic: stereo)
        guard listed(allowed), !listed(dciRates(ct, stereoscopic: stereo)) else { return [] }
        return [(.info, "the picture runs at \(r) fps, a SMPTE ST 429-2 frame rate for a \(ct.label) picture that the DCI specification does not name.",
                 "Not a defect: SMPTE ST 429-2 §8.3 Table 1 allows \(allowed.map(String.init).joined(separator: ", ")) fps for a \(ct.label) picture. DCI DCSS v1.5 §3.1.4.2 names 24 fps, and 48 fps for 2K only; this matters only where a delivery is specified as DCI-compliant.")]
    }

    @Sendable static func editRate(_ f: Fact) -> [Issue] {
        guard let d = f.dump, let s = sampleRate(of: f) else { return [] }
        guard s.isValid else {
            return [(.error, "the descriptor SampleRate \(s) is not a valid rate.", nil)]
        }
        guard let e = d.editRate else { return [] }
        guard e.isValid else { return [(.error, "the EditRate \(e) is not a valid rate.", nil)] }
        let stereo = f.isStereoscopic
        let ok = stereo ? MXFHeaderDump.Rational(e.num * 2, e.den).same(as: s) : e.same(as: s)
        guard !ok else { return [] }
        return [(.error, "the edit rate \(e) does not match the frame rate \(s)\(stereo ? " (stereoscopic: the edit rate shall be half)" : "").",
                 "SMPTE ST 429-2 §8.3.")]
    }

    /// ST 429-2 §8.3 Table 1.
    static let formats: [(w: Int, h: Int, ct: Container)] = [
        (2048, 858, .twoK), (1998, 1080, .twoK), (2048, 1080, .twoK),
        (4096, 1716, .fourK), (3996, 2160, .fourK), (4096, 2160, .fourK),
    ]

    @Sendable static func format(_ f: Fact) -> [Issue] {
        guard let (w, h) = size(f), let r = sampleRate(of: f), r.isValid else { return [] }
        let stereo = f.isStereoscopic
        let kind = stereo ? "stereoscopic" : "mono"
        let sizes = formats.filter { !stereo || $0.ct == .twoK }
        var out: [Issue] = []
        let fmt = sizes.first(where: { $0.w == w && $0.h == h })
        if fmt == nil {
            out.append((.warning, "\(w)×\(h) is not a ST 429-2 picture size for a \(kind) picture.",
                        "SMPTE ST 429-2 §8.3 Table 1 lists 2048×858, 1998×1080, 2048×1080\(stereo ? "" : ", 4096×1716, 3996×2160 and 4096×2160")."))
        }
        // The rate is judged even when the size is not a format: this is the
        // one rule that says a rate is outside the standard (DCI-MXF-PIC-RATE
        // used to say it too, and only for a known container).
        let allRates = Set(sizes.flatMap { standardRates($0.ct, stereoscopic: stereo) })
        guard allRates.contains(where: { MXFHeaderDump.Rational($0, 1).same(as: r) }) else {
            out.append((.warning, "\(r) fps is not a ST 429-2 frame rate for a \(kind) picture.",
                        "SMPTE ST 429-2 §8.3 Table 1."))
            return out
        }
        if let fmt, !standardRates(fmt.ct, stereoscopic: stereo).contains(where: { MXFHeaderDump.Rational($0, 1).same(as: r) }) {
            out.append((.warning, "\(w)×\(h) at \(r) fps is not a combination listed in ST 429-2 Table 1.",
                        "SMPTE ST 429-2 §8.3 Table 1."))
        }
        return out
    }

    @Sendable static func fill(_ f: Fact) -> [Issue] {
        guard let (w, h) = size(f), let max = container(of: f).maxSize else { return [] }
        if w > max.w || h > max.h {
            return [(.error, "the \(w)×\(h) picture is larger than the \(max.w)×\(max.h) container.",
                     "SMPTE ST 429-2 §8.3.")]
        }
        guard w == max.w || h == max.h else {
            return [(.error, "the \(w)×\(h) picture touches neither the width nor the height of the \(max.w)×\(max.h) container.",
                     "SMPTE ST 429-2 §8.3: a picture shall fill one dimension of its container.")]
        }
        return []
    }

    // MARK: Essence element key

    @Sendable static func elementKey(_ f: Fact) -> [Issue] {
        guard let k = f.essenceElementKey else {
            // Nothing to judge only when the file could not be walked at all;
            // a header that reads but no essence element is a defect.
            guard f.dump?.pictureDescriptor != nil else { return [] }
            return [(.error, "no picture essence element was found after the header.",
                     "SMPTE ST 429-4 §7.2.")]
        }
        guard k[12] != 0x15 || k[13] != 0x01 || k[14] != 0x08 else { return [] }
        return [(.error, "the picture essence element key is \(hex(k)); bytes 13 to 15 shall be 15 01 08.",
                 "SMPTE ST 429-4 §7.2 Table 1; 09 at byte 15 means clip-wrapping."
                    + (f.keyFromTriplet ? " Read from the encrypted triplet's SourceKey." : ""))]
    }

    // MARK: Composition

    /// Every picture track file of a composition declares the same rate.
    /// `ST429-2-PICTURE-COHERENT` compares what the CPL says; this compares
    /// what the files say.
    struct CPLRate: ValidationRule {
        let id = "MXF-PIC-CPL-RATE"
        let clause = "SMPTE ST 429-2 §8.8"
        let name = "Picture track files of a composition share one frame rate"
        let scope = RuleScope.cpl
        let severity = Severity.error

        func applies(to ctx: PackageContext) -> Bool {
            ctx.pictureDescriptorFacts.filter { PictureDescriptorRules.sampleRate(of: $0) != nil }.count > 1
        }

        func check(_ ctx: PackageContext) -> [Finding] {
            let byID = Dictionary(ctx.pictureDescriptorFacts.compactMap { f in f.assetID.map { ($0, f) } },
                                  uniquingKeysWith: { a, _ in a })
            var out: [Finding] = []
            for cpl in ctx.cpls {
                let facts = cpl.reels.compactMap { $0.picture?.id }.compactMap { byID[$0] }
                    .filter { PictureDescriptorRules.sampleRate(of: $0) != nil }
                guard let first = facts.first, let r0 = PictureDescriptorRules.sampleRate(of: first) else { continue }
                for f in facts.dropFirst() {
                    guard let r = PictureDescriptorRules.sampleRate(of: f), !r.same(as: r0) else { continue }
                    out.append(Finding(ruleID: id, clause: clause, severity: .error,
                                       message: "\(cplName(cpl)): \(f.relativePath) runs at \(r) where \(first.relativePath) runs at \(r0).",
                                       detail: "Every reel of a composition shall carry the same frame rate.",
                                       assetPath: f.relativePath, cplID: cpl.id))
                }
            }
            return out
        }
    }
}
