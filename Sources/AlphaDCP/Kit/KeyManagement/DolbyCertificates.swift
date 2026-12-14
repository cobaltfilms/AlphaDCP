import Foundation
import AlphaSubDCPWrite

// MARK: - Certificates from Dolby's own lookup
//
// Every other maker hands a server's certificate out on request, behind an
// account, or from the server's own menu. Dolby publishes them: the page at
// dolbycustomer.com/cinema/Certificates takes serial numbers and answers with
// the certificate archive of each — for Dolby's servers and media blocks, for
// the Doremi line Dolby took over, and for NEC's IMS, which is a Dolby IMS2000
// under another name. No account, the same form anyone fills in a browser.
//
// So a booker who is read a serial number over the phone no longer has to
// leave the app for a browser, unzip an archive of eight files, and know
// which of the eight a KDM is addressed to. This asks the same page the same
// question, and takes from each archive the one certificate a KDM targets.
//
// What the page answers is somebody else's HTML and somebody else's archive:
// both are read as data. A link is only followed when it is the download
// address of that same site, and only a single named entry is ever read out
// of an archive — nothing is unpacked onto the disk.

public enum DolbyCertificates {

    public static let host = "www.dolbycustomer.com"
    /// The form, as a person opens it in a browser.
    public static let pageURL = URL(string: "https://www.dolbycustomer.com/cinema/Certificates")!
    /// Dolby's own guide to where each product carries its serial number.
    public static let serialGuideURL = URL(string:
        "https://www.dolbycustomer.com/cinema/Content/Dolby_Digital_Cinema_Serial_Number_Lookup_v2.pdf")!
    static let lookupURL = URL(string:
        "https://www.dolbycustomer.com/cinema/Certificates/GetFilesAjax?Length=12")!
    static let downloadPath = "/cinema/Certificates/Download"

    /// How many serial numbers one lookup carries. A cinema has a dozen
    /// screens; a list of hundreds is a mirror of the site, which is not what
    /// the page is for.
    public static let maxSerials = 40
    /// An archive is a few kilobytes. Anything far beyond is not one.
    static let maxDownloadBytes = 2_000_000

    // MARK: What the page offers

    /// Which standard a certificate is for, when the file name says so.
    public enum Flavour: String, Equatable, Sendable {
        /// A SMPTE certificate — what a KDM is addressed to.
        case smpte
        /// The MPEG Interop certificate some products carry beside it.
        case interop
        /// One archive holding both; the SMPTE one is taken from it.
        case combined
    }

    /// One file the page offers for a serial number.
    public struct Offer: Identifiable, Equatable, Hashable, Sendable {
        public var serial: String
        public var fileName: String
        public var url: URL
        /// The product the file name states: "IMS3000", "CAT862", "DCP2000"…
        public var product: String
        public var flavour: Flavour
        /// The page found no certificate under the serial as typed, but a
        /// reissued one that replaces it.
        public var isLaterVersion: Bool

        public var id: String { "\(serial)|\(fileName)" }

        public init(serial: String, fileName: String, url: URL, product: String,
                    flavour: Flavour, isLaterVersion: Bool = false) {
            self.serial = serial
            self.fileName = fileName
            self.url = url
            self.product = product
            self.flavour = flavour
            self.isLaterVersion = isLaterVersion
        }
    }

    /// The page's answer for one serial number.
    public struct SerialResult: Identifiable, Equatable, Sendable {
        public var serial: String
        public var offers: [Offer]

        public var id: String { serial }
        public var isFound: Bool { !offers.isEmpty }

        /// Two different products carry this number — a CAT745 and a DSP100
        /// share a range — and only the person who has the unit knows which.
        public var isAmbiguous: Bool { Set(offers.map(\.product)).count > 1 }

        /// What is ticked before anyone chooses: the SMPTE certificate, and
        /// nothing at all when the number belongs to two products.
        public var preselected: Set<String> {
            guard !isAmbiguous else { return [] }
            return Set(offers.filter { $0.flavour != .interop }.map(\.id))
        }

        public init(serial: String, offers: [Offer]) {
            self.serial = serial
            self.offers = offers
        }
    }

    public enum LookupError: LocalizedError, Equatable {
        case noSerials
        case tooManySerials(Int)
        case server(Int)
        case unreadableAnswer
        case notAnArchive(String)
        case noCertificate(String)
        case tooLarge(String)

        public var errorDescription: String? {
            switch self {
            case .noSerials:
                return String(localized: "Type at least one serial number.")
            case .tooManySerials(let count):
                let countText = "\(count)", maxText = "\(DolbyCertificates.maxSerials)"
                return String(localized: "\(countText) serial numbers is more than one lookup takes (\(maxText)). Look them up in smaller batches.")
            case .server(let status):
                let statusText = "\(status)"
                return String(localized: "Dolby's certificate site answered with an error (HTTP \(statusText)). Try again later, or use the page in a browser.")
            case .unreadableAnswer:
                return String(localized: "Dolby's certificate site answered in a form AlphaDCP does not recognise. The page may have changed: use it in a browser, and add the certificate file by hand.")
            case .notAnArchive(let file):
                return String(localized: "\(file) is neither a certificate nor an archive of certificates.")
            case .noCertificate(let file):
                return String(localized: "\(file) holds no certificate a KDM can be addressed to.")
            case .tooLarge(let file):
                return String(localized: "\(file) is far larger than a certificate archive, and was not read.")
            }
        }
    }

    // MARK: Serial numbers

    /// The serial numbers in what was typed or pasted: separated by commas,
    /// semicolons, spaces or line breaks, each once, in the order given.
    /// Letters are kept — a CAT745 can be "H0003100", a CP850 "F4900001" —
    /// and anything else a spreadsheet cell drags along is dropped.
    public static func serials(in text: String) -> [String] {
        var out: [String] = []
        var seen = Set<String>()
        let separators = CharacterSet(charactersIn: ",;").union(.whitespacesAndNewlines)
        for piece in text.components(separatedBy: separators) {
            let serial = String(piece.unicodeScalars.filter {
                $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "-")
            }).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
            guard !serial.isEmpty, serial.count <= 24, serial.contains(where: \.isNumber),
                  seen.insert(serial.uppercased()).inserted else { continue }
            out.append(serial)
        }
        return out
    }

    // MARK: The lookup

    /// The form submission, as the page's own script sends it.
    public static func lookupRequest(serials: [String]) -> URLRequest {
        var request = URLRequest(url: lookupURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("application/x-www-form-urlencoded; charset=UTF-8",
                         forHTTPHeaderField: "Content-Type")
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-")
        let value = serials.joined(separator: ", ")
            .addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        request.httpBody = Data("serialNumbersString=\(value)".utf8)
        return request
    }

    /// The page's answer, read: one result per serial number, in its order.
    ///
    /// The answer is a fragment of HTML with a heading per serial number and
    /// under it either download links or a sentence saying there is none. An
    /// answer holding no such heading at all is not one this understands.
    public static func parse(lookup html: String) -> [SerialResult]? {
        let marker = "Certificate(s) for SN"
        let blocks = html.components(separatedBy: marker)
        guard blocks.count > 1 else { return nil }
        var out: [SerialResult] = []
        for block in blocks.dropFirst() {
            guard let serial = firstMatch(#"<strong>\s*([^<]*?)\s*</strong>"#, in: block) else { continue }
            var offers: [Offer] = []
            // Row by row: "a later version" is said in the row above the
            // link it is about.
            var laterPending = false
            for row in block.components(separatedBy: "<tr") {
                if row.contains("later version") { laterPending = true }
                guard let href = firstMatch(#"href\s*=\s*['"]([^'"]+)['"]"#, in: row),
                      let url = downloadURL(fromHref: href),
                      let file = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                        .queryItems?.first(where: { $0.name == "file" })?.value,
                      isPlainFileName(file) else { continue }
                let (product, flavour) = describe(fileName: file)
                let offer = Offer(serial: serial, fileName: file, url: url, product: product,
                                  flavour: flavour, isLaterVersion: laterPending)
                laterPending = false
                if !offers.contains(where: { $0.fileName == file }) { offers.append(offer) }
            }
            out.append(SerialResult(serial: serial, offers: offers))
        }
        return out.isEmpty ? nil : out
    }

    /// The address a link in the answer points at — only when it is this
    /// site's own download address. The answer is remote text; a link to
    /// anywhere else is not followed.
    static func downloadURL(fromHref href: String) -> URL? {
        let decoded = href.replacingOccurrences(of: "&amp;", with: "&")
        guard let relative = URLComponents(string: decoded) else { return nil }
        if let linkHost = relative.host, linkHost.lowercased() != host { return nil }
        if let scheme = relative.scheme, scheme.lowercased() != "https" { return nil }
        guard relative.path.caseInsensitiveCompare(downloadPath) == .orderedSame,
              let items = relative.queryItems, !items.isEmpty else { return nil }
        var absolute = URLComponents()
        absolute.scheme = "https"
        absolute.host = host
        absolute.path = downloadPath
        absolute.queryItems = items
        return absolute.url
    }

    /// A file name and nothing else: no folder, no way up.
    static func isPlainFileName(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 120 && !name.contains("/") && !name.contains("\\")
            && !name.contains("..") && !name.hasPrefix(".")
    }

    /// What a file name says about itself.
    ///
    ///     Dolby-IMB-234500.dcicerts.zip           IMB       both in one
    ///     cert_Dolby-IMS3000-360100-03-SMPTE.zip  IMS3000   SMPTE
    ///     cert_Dolby-IMS3000-360100-03-MPEG.zip   IMS3000   Interop
    ///     cert_Dolby256-CAT862-511500.zip         CAT862    SMPTE
    static func describe(fileName: String) -> (product: String, flavour: Flavour) {
        var stem = fileName
        for suffix in [".dcicerts.zip", ".certs.zip", ".zip", ".pem.crt", ".pem", ".crt"]
        where stem.lowercased().hasSuffix(suffix) {
            stem = String(stem.dropLast(suffix.count))
            break
        }
        let combined = fileName.lowercased().hasSuffix(".dcicerts.zip")
            || fileName.lowercased().hasSuffix(".certs.zip")
        var flavour: Flavour = combined ? .combined : .smpte
        let upper = stem.uppercased()
        if upper.hasSuffix("-MPEG") || upper.contains(".CERT.MPEG") || upper.contains("_MPEG") {
            flavour = .interop
        }
        if stem.hasPrefix("cert_") { stem = String(stem.dropFirst(5)) }
        // "<make>-<product>-<serial>…": the product is the second field, or
        // the last dotted piece of the first when the make carries the roles
        // ("RMB_SPB_MDE_FMA.Dolby-CP850-F4900001").
        let fields = stem.split(separator: "-").map(String.init)
        let product = fields.count >= 2 ? fields[1] : stem
        return (product, flavour)
    }

    // MARK: Inside an archive

    /// The entry of an archive a KDM is addressed to, by its name.
    ///
    /// A Doremi-line archive holds a certificate per purpose —
    ///
    ///     ….cert.sha256.pem        the SMPTE security manager: the KDM target
    ///     ….cert.mpeg.pem          the MPEG Interop one
    ///     ….cert.sms.pem           the screen management system: not a target
    ///     ….cert.sha256_sign.pem   the log signer: not a target
    ///     ….chain.*.pem            each of those with its chain
    ///
    /// — and a Dolby-line archive holds one certificate in three spellings
    /// (`.pem.crt`, `.pem`, `.der.crt`) and its chain. The oldest DCP2000
    /// archives have no sha256 certificate; their sha1 one is the target.
    public static func leafEntry(among names: [String]) -> String? {
        let plain = names.filter { isPlainFileName($0) }
        func first(where test: (String) -> Bool) -> String? {
            plain.filter { test($0.lowercased()) }.sorted().first
        }
        let notChain: (String) -> Bool = { !$0.contains("chain") }
        return first { $0.hasSuffix(".cert.sha256.pem") }
            ?? first { $0.hasSuffix(".cert.sha1.pem") }
            ?? first { $0.hasSuffix(".pem.crt") && notChain($0) }
            ?? first { $0.hasSuffix(".pem") && notChain($0) && !$0.contains(".cert.") }
            ?? first { $0.hasSuffix(".der.crt") && notChain($0) }
    }

    /// The KDM certificate in what was downloaded: the file itself when it
    /// is a certificate, the right entry when it is an archive. Returned as
    /// PEM, having been parsed — an archive entry that is not a certificate,
    /// or is a certificate authority, is refused here, not later.
    public static func leaf(inDownload data: Data, named fileName: String) throws -> Data {
        guard data.count <= maxDownloadBytes else { throw LookupError.tooLarge(fileName) }
        let candidate: Data
        if data.starts(with: [0x50, 0x4B]) {
            let work = FileManager.default.temporaryDirectory
                .appendingPathComponent("AlphaDCP-Dolby-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: work) }
            let archive = work.appendingPathComponent("archive.zip")
            try data.write(to: archive)
            let listing = try unzip(["-Z1", archive.path])
            let names = String(decoding: listing, as: UTF8.self)
                .split(whereSeparator: \.isNewline).map(String.init)
            guard let entry = leafEntry(among: names) else { throw LookupError.noCertificate(fileName) }
            // One entry, to a pipe. Its name is matched literally: the
            // brackets and stars unzip would read as a pattern are escaped.
            candidate = try unzip(["-p", archive.path, escapedForUnzip(entry)])
        } else {
            candidate = data
        }
        guard candidate.count <= maxDownloadBytes,
              let certificate = CertificateInfo.certificates(in: candidate).first else {
            throw data.starts(with: [0x50, 0x4B]) ? LookupError.noCertificate(fileName)
                                                    : LookupError.notAnArchive(fileName)
        }
        let info = CertificateInfo.inspect(certificate)
        guard !info.isCertificateAuthority else { throw LookupError.noCertificate(fileName) }
        return Data(CertificateInfo.pem(certificate).utf8)
    }

    static func escapedForUnzip(_ name: String) -> String {
        var out = ""
        for character in name {
            if "[]*?\\".contains(character) { out.append("\\") }
            out.append(character)
        }
        return out
    }

    private static func unzip(_ arguments: [String]) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        process.arguments = arguments
        let out = Pipe()
        process.standardOutput = out
        // Not a pipe nobody reads: unzip's warnings would fill it (512 bytes
        // on a Mac short of kernel pipe memory) and stop it mid-write while
        // stdout is being read to its end.
        process.standardError = FileHandle.nullDevice
        try process.run()
        // Read before waiting: an entry larger than the pipe's buffer would
        // otherwise never finish writing.
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw LookupError.notAnArchive(arguments.dropFirst().first.map {
                URL(fileURLWithPath: $0).lastPathComponent } ?? "")
        }
        return data
    }

    /// The name the certificate is filed under once fetched, which becomes
    /// the screen's first name in the address book: "Dolby-IMS3000-360100-03".
    public static func certificateFileName(for offer: Offer) -> String {
        var stem = offer.fileName
        for suffix in [".dcicerts.zip", ".certs.zip", ".zip", ".pem.crt", ".pem", ".crt"]
        where stem.lowercased().hasSuffix(suffix) {
            stem = String(stem.dropLast(suffix.count))
            break
        }
        if stem.hasPrefix("cert_") { stem = String(stem.dropFirst(5)) }
        for suffix in ["-SMPTE", ".cert.sha256", ".cert.sha1"] where stem.hasSuffix(suffix) {
            stem = String(stem.dropLast(suffix.count))
        }
        return DCPKDMTargets.sanitisedName(stem) + ".pem"
    }

    // MARK: Over the network

    /// One request, one answer. `URLSession.shared.data(for:)` in the app; a
    /// canned answer in the tests.
    public typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    public static let session: Transport = { request in
        try await URLSession.shared.data(for: request)
    }

    /// Asks the page for these serial numbers.
    public static func lookup(serials: [String],
                              transport: Transport = session) async throws -> [SerialResult] {
        guard !serials.isEmpty else { throw LookupError.noSerials }
        guard serials.count <= maxSerials else { throw LookupError.tooManySerials(serials.count) }
        let (data, response) = try await transport(lookupRequest(serials: serials))
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw LookupError.server(http.statusCode)
        }
        guard let results = parse(lookup: String(decoding: data, as: UTF8.self)) else {
            throw LookupError.unreadableAnswer
        }
        return results
    }

    /// What became of one offer.
    public struct Fetched: Sendable {
        public var offer: Offer
        /// The certificate, written as a PEM file — or why there is none.
        public var result: Result<URL, Error>
    }

    /// Downloads each offer and writes the KDM certificate it holds into
    /// `directory`, one after the other. One failure does not stop the rest.
    public static func fetch(_ offers: [Offer], into directory: URL,
                             transport: Transport = session) async -> [Fetched] {
        var out: [Fetched] = []
        for offer in offers {
            do {
                var request = URLRequest(url: offer.url)
                request.timeoutInterval = 60
                let (data, response) = try await transport(request)
                if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                    throw LookupError.server(http.statusCode)
                }
                let pem = try leaf(inDownload: data, named: offer.fileName)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let file = directory.appendingPathComponent(certificateFileName(for: offer))
                try pem.write(to: file, options: .atomic)
                out.append(Fetched(offer: offer, result: .success(file)))
            } catch {
                out.append(Fetched(offer: offer, result: .failure(error)))
            }
        }
        return out
    }

    // MARK: Small helpers

    private static func firstMatch(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges > 1, let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }
}
