import Foundation

// MARK: - The key-management address book
//
// The KDM Generator used to start from nothing every time: point it at a CERTS
// folder, issue, close. A facility issues for the same forty cinemas on every
// film it delivers, and the folder each cinema sent is somewhere in a mail
// archive. So the certificates are kept — one record per cinema or facility,
// one device per projector or server — along with what is needed to deliver
// to it: the booth's address and the language its projectionist reads.
//
// Three kinds of thing live here, and nothing else:
//   * sites       — cinemas (KDM recipients) and facilities (DKDM recipients:
//                   labs and distributors that issue their own KDMs), filed in
//                   folders under those two fixed categories;
//   * received DKDMs — KDMs addressed to THIS installation, kept as files so
//                   they can serve as the key source for re-issuing;
//   * history     — every KDM and DKDM issued from here.
//
// No AES key is ever written into the library. Keys stay in the content-key
// store (`DCPKeyBundle.keystoreDirectory`), where they have always been.

public struct KeyLibrary: Codable, Equatable, Sendable {
    public var formatVersion: Int = 1
    public var sites: [KeySite] = []
    public var folders: [KeyFolder] = []
    public var receivedDKDMs: [ReceivedDKDM] = []
    public var history: [IssuedKeyRecord] = []

    public init(sites: [KeySite] = [], folders: [KeyFolder] = [],
                receivedDKDMs: [ReceivedDKDM] = [], history: [IssuedKeyRecord] = []) {
        self.sites = sites
        self.folders = folders
        self.receivedDKDMs = receivedDKDMs
        self.history = history
    }

    // Decoded leniently: a library written by a later build with a field this
    // one does not know must still open, and a missing array is an empty one.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        formatVersion = try c.decodeIfPresent(Int.self, forKey: .formatVersion) ?? 1
        sites = try c.decodeIfPresent([KeySite].self, forKey: .sites) ?? []
        folders = try c.decodeIfPresent([KeyFolder].self, forKey: .folders) ?? []
        receivedDKDMs = try c.decodeIfPresent([ReceivedDKDM].self, forKey: .receivedDKDMs) ?? []
        history = try c.decodeIfPresent([IssuedKeyRecord].self, forKey: .history) ?? []
    }

    /// The device holding a certificate with this thumbprint, if any — the
    /// question every import asks before adding a projector twice.
    public func device(withThumbprint thumbprint: String) -> (site: KeySite, device: KeyDevice)? {
        for site in sites {
            if let device = site.devices.first(where: { $0.certificate.thumbprint == thumbprint }) {
                return (site, device)
            }
        }
        return nil
    }

    public func site(id: UUID) -> KeySite? { sites.first { $0.id == id } }

    public func folder(id: UUID) -> KeyFolder? { folders.first { $0.id == id } }

    /// Stamps every record that is new or differs from its counterpart in
    /// `previous`. A replica merge decides between two copies of a record by
    /// these stamps, so a record must carry them from the moment it changes —
    /// stamping on save rather than on edit would make every record look as
    /// new as the last one touched.
    public mutating func stampChanges(since previous: KeyLibrary, at date: Date, by station: String) {
        Self.stamp(&sites, previous: previous.sites, at: date, by: station)
        Self.stamp(&folders, previous: previous.folders, at: date, by: station)
        Self.stamp(&receivedDKDMs, previous: previous.receivedDKDMs, at: date, by: station)
        Self.stamp(&history, previous: previous.history, at: date, by: station)
    }

    /// An edit is stamped later than the version it replaced, whatever this
    /// station's clock says. Stations on a facility network often run without
    /// a time server, and a clock ten minutes fast elsewhere would otherwise
    /// make every correction made here, after seeing that station's version,
    /// lose to it — and a deletion lose to the record it deleted. One second
    /// is the smallest step the files can tell apart.
    ///
    /// `seen` gains the version it replaced, so a sync can tell an edit made
    /// after seeing a version from one made at the same time without it (see
    /// `holdsChangesMissing`).
    private static func stamp<R: KeyLibraryRecord>(_ records: inout [R], previous: [R],
                                                   at date: Date, by station: String) {
        let old = Dictionary(previous.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for i in records.indices where old[records[i].id] != records[i] {
            if let before = old[records[i].id] {
                records[i].updatedAt = max(date, before.updatedAt.addingTimeInterval(1))
                records[i].seen = before.seenIncludingItself
            } else {
                records[i].updatedAt = date
            }
            records[i].updatedBy = station
        }
    }
}

/// What every record in the library carries so two copies of it — one per
/// station sharing the library — can be told apart: when it last changed, and
/// where. The station is that installation's identifier (`KeyLibraryStation`),
/// not an account; it is there so a conflict can be explained, and to break a
/// tie deterministically.
public protocol KeyLibraryRecord: Identifiable, Equatable where ID == UUID {
    var updatedAt: Date { get set }
    var updatedBy: String { get set }
    /// The newest version of this record from each station that the station
    /// making this version had seen: station → that version's `updatedAt`.
    ///
    /// One pair — "built on version X" — is not enough with three stations.
    /// A laptop that adds a projector offline at 09:00, while the office edits
    /// at 10:00 and again at 11:00, holds a version older than the one the
    /// 11:00 edit was built on, and yet nobody at the office ever saw it. Only
    /// "the newest version from THAT station I had seen" tells the two apart.
    var seen: [String: Date] { get set }
}

extension KeyLibraryRecord {
    /// `seen`, with this version itself added: what a version made from this
    /// one has seen.
    public var seenIncludingItself: [String: Date] {
        KeyLibraryVersions.union(seen, [updatedBy: updatedAt])
    }

    /// Whether this version, which lost to `winner`, holds a change the
    /// winner was made without — two stations editing the same record at
    /// once, rather than one editing after it had seen the other's version.
    ///
    /// It was seen when the winner's author had seen this version's station
    /// up to this version or later. That holds for the winner's own station
    /// too: a version a sync pass made there by merging two others is not
    /// the predecessor of an edit typed there while the pass ran. A version
    /// that differs only in its stamps holds nothing to lose.
    public func holdsChangesMissing(from winner: Self) -> Bool {
        if updatedBy == winner.updatedBy, updatedAt == winner.updatedAt { return false }
        if KeyLibraryVersions.covers(winner.seen, at: updatedAt, by: updatedBy) { return false }
        return !sameContent(as: winner)
    }

    /// Equal once the stamps are set aside.
    public func sameContent(as other: Self) -> Bool {
        var a = self, b = other
        a.updatedAt = .distantPast; a.updatedBy = ""; a.seen = [:]
        b.updatedAt = .distantPast; b.updatedBy = ""; b.seen = [:]
        return a == b
    }
}

/// Version vectors, as `seen` keeps them.
public enum KeyLibraryVersions {
    /// Every station either side has seen, at the later of the two.
    public static func union(_ a: [String: Date], _ b: [String: Date]) -> [String: Date] {
        a.merging(b, uniquingKeysWith: { max($0, $1) })
    }

    /// Whether a version stamped `at` by `by` is among those `seen` covers.
    public static func covers(_ seen: [String: Date], at: Date, by: String) -> Bool {
        guard let seenAt = seen[by] else { return false }
        return at <= seenAt
    }
}

/// A folder inside one of the two categories.
///
/// A facility that issues for four hundred cinemas files them the way its
/// bookers think — by circuit, by country, by distributor — and a flat list
/// sorted by name serves none of those. Folders are only filing: they carry no
/// delivery settings and a site never inherits anything from the folder it is
/// in, so moving a site never changes what it receives.
public struct KeyFolder: Codable, Equatable, Hashable, Identifiable, Sendable, KeyLibraryRecord {
    public var id: UUID
    /// The category it lives under. Always the same as its parent's: the
    /// store keeps the two in step when a folder moves between categories.
    public var kind: KeySite.Kind
    public var name: String
    /// Nil when the folder sits directly under its category.
    public var parentID: UUID?
    public var updatedAt: Date
    /// The station that last changed it.
    public var updatedBy: String
    public var seen: [String: Date] = [:]

    public init(id: UUID = UUID(), kind: KeySite.Kind, name: String, parentID: UUID? = nil,
                updatedAt: Date = .distantPast, updatedBy: String = "") {
        self.id = id
        self.kind = kind
        self.name = name
        self.parentID = parentID
        self.updatedAt = updatedAt
        self.updatedBy = updatedBy
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        kind = (try? c.decodeIfPresent(KeySite.Kind.self, forKey: .kind)) ?? .cinema
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        parentID = try c.decodeIfPresent(UUID.self, forKey: .parentID)
        updatedAt = (try? c.decodeIfPresent(Date.self, forKey: .updatedAt)) ?? .distantPast
        updatedBy = (try? c.decodeIfPresent(String.self, forKey: .updatedBy)) ?? ""
        seen = (try? c.decodeIfPresent([String: Date].self, forKey: .seen)) ?? [:]
    }
}

/// A cinema, or a facility that receives DKDMs.
public struct KeySite: Codable, Equatable, Hashable, Identifiable, Sendable, KeyLibraryRecord {
    public enum Kind: String, Codable, CaseIterable, Sendable {
        /// Projectors and media blocks: the recipients of KDMs.
        case cinema
        /// Labs, distributors, other mastering houses: the recipients of
        /// DKDMs, who issue the cinema KDMs themselves.
        case facility
    }

    public var id: UUID
    public var kind: Kind
    public var name: String
    public var city: String
    public var country: String
    /// Where the KDMs are sent. Several addresses, comma-separated, are
    /// passed to the mail client as given.
    public var email: String
    /// The projectionist's language, as a `KDMDelivery.Language` raw value.
    /// A String rather than the enum so the Kit stays free of delivery text.
    public var languageCode: String
    public var notes: String
    public var devices: [KeyDevice]
    /// The folder it is filed in; nil at the root of its category. A folder
    /// that no longer exists counts as nil — a site is never hidden because
    /// its folder was removed at another station.
    public var folderID: UUID?
    public var updatedAt: Date
    /// The station that last changed it.
    public var updatedBy: String
    public var seen: [String: Date] = [:]

    public init(id: UUID = UUID(), kind: Kind = .cinema, name: String,
                city: String = "", country: String = "", email: String = "",
                languageCode: String = "en", notes: String = "",
                devices: [KeyDevice] = [], folderID: UUID? = nil,
                updatedAt: Date = .distantPast, updatedBy: String = "") {
        self.id = id
        self.kind = kind
        self.name = name
        self.city = city
        self.country = country
        self.email = email
        self.languageCode = languageCode
        self.notes = notes
        self.devices = devices
        self.folderID = folderID
        self.updatedAt = updatedAt
        self.updatedBy = updatedBy
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        kind = (try? c.decodeIfPresent(Kind.self, forKey: .kind)) ?? .cinema
        name = try c.decode(String.self, forKey: .name)
        city = try c.decodeIfPresent(String.self, forKey: .city) ?? ""
        country = try c.decodeIfPresent(String.self, forKey: .country) ?? ""
        email = try c.decodeIfPresent(String.self, forKey: .email) ?? ""
        languageCode = try c.decodeIfPresent(String.self, forKey: .languageCode) ?? "en"
        notes = try c.decodeIfPresent(String.self, forKey: .notes) ?? ""
        devices = try c.decodeIfPresent([KeyDevice].self, forKey: .devices) ?? []
        // Written by 1.3.1 and earlier without these: everything is at its
        // category root, and older than anything edited since.
        folderID = try? c.decodeIfPresent(UUID.self, forKey: .folderID)
        updatedAt = (try? c.decodeIfPresent(Date.self, forKey: .updatedAt)) ?? .distantPast
        updatedBy = (try? c.decodeIfPresent(String.self, forKey: .updatedBy)) ?? ""
        seen = (try? c.decodeIfPresent([String: Date].self, forKey: .seen)) ?? [:]
    }

    /// The worst expiry among this site's devices — what the site list badges.
    public func worstExpiry(at now: Date = Date()) -> CertificateInfo.Expiry {
        var worst = CertificateInfo.Expiry.valid
        for device in devices {
            let e = device.certificate.expiry(at: now)
            switch (e, worst) {
            case (.expired, _): return .expired
            case (.expiresSoon(let d), .expiresSoon(let w)): worst = .expiresSoon(days: min(d, w))
            case (.expiresSoon, _): worst = e
            default: break
            }
        }
        return worst
    }
}

/// One projector, IMB or server, and the certificate it was delivered with.
public struct KeyDevice: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: UUID
    /// The screen, as the cinema names it: "Salle 1", "Screen 3 — IMAX".
    public var name: String
    /// The certificate file inside the library's Certificates folder.
    public var certificateFile: String
    /// The name the cinema gave the file. KDMs are named after it, which is
    /// how easyDCP names them and how a booth already files them.
    public var originalFilename: String
    public var certificate: CertificateInfo
    public var added: Date

    public init(id: UUID = UUID(), name: String, certificateFile: String,
                originalFilename: String, certificate: CertificateInfo,
                added: Date = Date()) {
        self.id = id
        self.name = name
        self.certificateFile = certificateFile
        self.originalFilename = originalFilename
        self.certificate = certificate
        self.added = added
    }
}

/// A KDM addressed to this installation, kept as a key source.
///
/// A distributor sends a DKDM so that we can issue the cinema KDMs ourselves.
/// Its keys go into the content-key store like any other imported KDM — that
/// is what lets the package open here — and the FILE is kept, because its
/// validity window bounds every KDM issued from it: a KDM may not outlive the
/// DKDM that authorised it.
public struct ReceivedDKDM: Codable, Equatable, Hashable, Identifiable, Sendable, KeyLibraryRecord {
    public var id: UUID
    /// The stored copy inside the library's DKDMs folder.
    public var file: String
    public var originalFilename: String
    public var contentTitle: String
    public var cplID: UUID
    public var notBefore: Date
    public var notAfter: Date
    public var keyCount: Int
    /// Who it was addressed to — this installation, by construction.
    public var recipientSubject: String
    public var received: Date
    /// SHA-256 of the file, so the same DKDM dropped twice is kept once.
    public var contentHash: String
    /// The station that received it — the one whose signer opened it and put
    /// its keys in that Mac's content-key store. With a shared library the
    /// record reaches every station, but the keys only ever exist where it was
    /// received; empty when that is not known.
    public var receivedBy: String
    public var updatedAt: Date
    public var updatedBy: String
    public var seen: [String: Date] = [:]

    public init(id: UUID = UUID(), file: String, originalFilename: String,
                contentTitle: String, cplID: UUID, notBefore: Date, notAfter: Date,
                keyCount: Int, recipientSubject: String, received: Date = Date(),
                contentHash: String, receivedBy: String = "",
                updatedAt: Date = .distantPast, updatedBy: String = "") {
        self.id = id
        self.file = file
        self.originalFilename = originalFilename
        self.contentTitle = contentTitle
        self.cplID = cplID
        self.notBefore = notBefore
        self.notAfter = notAfter
        self.keyCount = keyCount
        self.recipientSubject = recipientSubject
        self.received = received
        self.contentHash = contentHash
        self.receivedBy = receivedBy
        self.updatedAt = updatedAt
        self.updatedBy = updatedBy
    }

    // Every field as strict as before except the stamps and the receiving
    // station, which a library written by 1.3.1 and earlier does not have.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        file = try c.decode(String.self, forKey: .file)
        originalFilename = try c.decode(String.self, forKey: .originalFilename)
        contentTitle = try c.decode(String.self, forKey: .contentTitle)
        cplID = try c.decode(UUID.self, forKey: .cplID)
        notBefore = try c.decode(Date.self, forKey: .notBefore)
        notAfter = try c.decode(Date.self, forKey: .notAfter)
        keyCount = try c.decode(Int.self, forKey: .keyCount)
        recipientSubject = try c.decode(String.self, forKey: .recipientSubject)
        received = try c.decode(Date.self, forKey: .received)
        contentHash = try c.decode(String.self, forKey: .contentHash)
        receivedBy = (try? c.decodeIfPresent(String.self, forKey: .receivedBy)) ?? ""
        updatedAt = (try? c.decodeIfPresent(Date.self, forKey: .updatedAt)) ?? .distantPast
        updatedBy = (try? c.decodeIfPresent(String.self, forKey: .updatedBy)) ?? ""
        seen = (try? c.decodeIfPresent([String: Date].self, forKey: .seen)) ?? [:]
    }

    public func isUsable(at now: Date = Date()) -> Bool {
        now >= notBefore && now < notAfter
    }
}

/// One KDM or DKDM issued from this installation.
public struct IssuedKeyRecord: Codable, Equatable, Hashable, Identifiable, Sendable, KeyLibraryRecord {
    public enum Kind: String, Codable, Sendable { case kdm, dkdm }

    public var id: UUID
    public var issued: Date
    public var kind: Kind
    public var contentTitle: String
    /// What the keys were taken from — a digest or DKDM file name.
    public var sourceName: String
    /// The key source's path at the time, so "issue again" can find it.
    public var sourcePath: String?
    /// The address-book site and device, when the recipient came from there.
    public var siteID: UUID?
    public var deviceID: UUID?
    /// Names as they were at issue time: a renamed or deleted site must not
    /// rewrite what the history says was sent.
    public var siteName: String
    public var deviceName: String
    public var thumbprint: String?
    public var notBefore: Date
    public var notAfter: Date
    public var files: [String]
    /// When the covering email was handed to the mail client.
    public var emailed: Date?
    public var updatedAt: Date
    public var updatedBy: String
    public var seen: [String: Date] = [:]

    public init(id: UUID = UUID(), issued: Date = Date(), kind: Kind,
                contentTitle: String, sourceName: String, sourcePath: String? = nil,
                siteID: UUID? = nil, deviceID: UUID? = nil,
                siteName: String, deviceName: String, thumbprint: String? = nil,
                notBefore: Date, notAfter: Date, files: [String], emailed: Date? = nil,
                updatedAt: Date = .distantPast, updatedBy: String = "") {
        self.id = id
        self.issued = issued
        self.kind = kind
        self.contentTitle = contentTitle
        self.sourceName = sourceName
        self.sourcePath = sourcePath
        self.siteID = siteID
        self.deviceID = deviceID
        self.siteName = siteName
        self.deviceName = deviceName
        self.thumbprint = thumbprint
        self.notBefore = notBefore
        self.notAfter = notAfter
        self.files = files
        self.emailed = emailed
        self.updatedAt = updatedAt
        self.updatedBy = updatedBy
    }

    // As strict as the synthesised decoder was, except for the stamps.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        issued = try c.decode(Date.self, forKey: .issued)
        kind = try c.decode(Kind.self, forKey: .kind)
        contentTitle = try c.decode(String.self, forKey: .contentTitle)
        sourceName = try c.decode(String.self, forKey: .sourceName)
        sourcePath = try c.decodeIfPresent(String.self, forKey: .sourcePath)
        siteID = try c.decodeIfPresent(UUID.self, forKey: .siteID)
        deviceID = try c.decodeIfPresent(UUID.self, forKey: .deviceID)
        siteName = try c.decode(String.self, forKey: .siteName)
        deviceName = try c.decode(String.self, forKey: .deviceName)
        thumbprint = try c.decodeIfPresent(String.self, forKey: .thumbprint)
        notBefore = try c.decode(Date.self, forKey: .notBefore)
        notAfter = try c.decode(Date.self, forKey: .notAfter)
        files = try c.decode([String].self, forKey: .files)
        emailed = try c.decodeIfPresent(Date.self, forKey: .emailed)
        updatedAt = (try? c.decodeIfPresent(Date.self, forKey: .updatedAt)) ?? .distantPast
        updatedBy = (try? c.decodeIfPresent(String.self, forKey: .updatedBy)) ?? ""
        seen = (try? c.decodeIfPresent([String: Date].self, forKey: .seen)) ?? [:]
    }

    public func isActive(at now: Date = Date()) -> Bool {
        now >= notBefore && now < notAfter
    }
}
