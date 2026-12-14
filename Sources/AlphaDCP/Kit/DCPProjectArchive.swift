import Foundation
import AlphaSubCore

// MARK: - The .alphadcp archive
//
// A close port of `ProjectArchive` (Sources/AlphaSub/App/ProjectArchive.swift):
// same `/usr/bin/ditto` zip/unzip, same staging-directory + `defer` cleanup,
// same atomic-ish temp-zip-then-move write.
//
// An `.alphadcp` file is a plain zip archive containing:
//   • `project.json`          — the `DCPProject` (compositions, sources, naming,
//                               packaging, CPL metadata, markers, bookmarks).
//   • `manifest.json`         — which AlphaDCP created the project and which
//                               saved it last (format 2, 1.2.1 onwards; an
//                               older file has none).
//   • `subtitles/<uuid>.json` — one AlphaSubCore `Track` per `DCPSubtitleSource`
//                               whose `origin` is `.embedded(entry:)`. The
//                               `entry` associated value is the archive-relative
//                               path, so write and read stay symmetric.
//
// Sources whose origin is `.file` or `.mxf` are external references and are
// never embedded — the archive stores only their paths (inside `project.json`).
//
// Opening runs `DCPProjectUpgrader`, so the caller always gets a project in the
// current format, together with what the upgrade changed.
//
// No `UTType` is declared here: this headless target does not import
// UniformTypeIdentifiers. The app layer owns the exported type declaration
// (`be.cobaltfilms.alphadcp.project`, conforming to `.zip`).

public enum DCPProjectArchive {

    public static let fileExtension = "alphadcp"
    public static let projectEntry = "project.json"
    public static let manifestEntry = "manifest.json"
    public static let subtitlesDirectory = "subtitles"

    /// The canonical archive-relative entry path for an embedded source.
    public static func embeddedEntry(for sourceID: UUID) -> String {
        "\(subtitlesDirectory)/\(sourceID.uuidString).json"
    }

    public enum ArchiveError: LocalizedError {
        case message(String)
        case unsupportedFormatVersion(found: Int, supported: Int)

        public var errorDescription: String? {
            switch self {
            case .message(let m): return m
            case .unsupportedFormatVersion(let found, let supported):
                return "This project was saved by a newer version of AlphaDCP "
                    + "(format \(found); this build reads up to format \(supported)). "
                    + "Please update the app."
            }
        }
    }

    // MARK: Manifest

    /// `manifest.json`: which AlphaDCP made the project and which saved it
    /// last. A file from before format 2 has none, and its `createdWith` then
    /// stays unknown rather than guessed.
    public struct Manifest: Codable, Sendable, Equatable {
        public var formatVersion: Int
        public var createdWith: String?
        public var lastSavedWith: String?
        public var savedAt: String?

        public init(formatVersion: Int, createdWith: String?, lastSavedWith: String?, savedAt: String?) {
            self.formatVersion = formatVersion
            self.createdWith = createdWith
            self.lastSavedWith = lastSavedWith
            self.savedAt = savedAt
        }

        /// The manifest for a save by `app`. A project that has never been
        /// saved (`previous` nil) was created by this app; otherwise whoever
        /// created it stays recorded, unknown included.
        public static func saving(previous: Manifest?, by app: String?, at date: Date = Date()) -> Manifest {
            Manifest(formatVersion: DCPProject.currentFormatVersion,
                     createdWith: previous == nil ? app : previous?.createdWith,
                     lastSavedWith: app,
                     savedAt: ISO8601DateFormatter().string(from: date))
        }
    }

    // MARK: Fields this build does not know

    /// JSON a newer AlphaDCP wrote that this build has no field for.
    ///
    /// Codable drops unknown keys, so opening a newer project and saving it
    /// would erase whatever the newer version added — exactly what 1.0.15
    /// does to a 1.2.0 project. They are found by comparing the file's JSON
    /// with the same project re-encoded: a key in the file that the round trip
    /// lost is one this build cannot represent. A field this build DOES know
    /// is never in here, so clearing it (an optional set to nil, which is not
    /// encoded) stays cleared on save instead of coming back from the file.
    ///
    /// Only object keys are tracked. Inside arrays (compositions, reels)
    /// elements cannot be matched up without a schema per type, so an unknown
    /// key there is still lost.
    public struct PreservedFields: Sendable, Equatable {
        public struct Entry: Sendable, Equatable {
            public let path: [String]
            public let json: Data
        }

        public private(set) var entries: [Entry] = []

        public init() {}

        public var isEmpty: Bool { entries.isEmpty }

        /// The keys of `original` that `roundTrip` lost.
        static func unknown(in original: Data, roundTrip: Data) -> PreservedFields {
            var found = PreservedFields()
            guard let file = try? JSONSerialization.jsonObject(with: original),
                  let known = try? JSONSerialization.jsonObject(with: roundTrip) else { return found }
            collect(file, known, path: [], into: &found.entries)
            return found
        }

        private static func collect(_ original: Any, _ roundTrip: Any?, path: [String], into entries: inout [Entry]) {
            guard let object = original as? [String: Any] else { return }
            let known = roundTrip as? [String: Any]
            for key in object.keys.sorted() {
                guard let value = object[key] else { continue }
                if let counterpart = known?[key] {
                    collect(value, counterpart, path: path + [key], into: &entries)
                } else if let json = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]) {
                    entries.append(Entry(path: path + [key], json: json))
                }
            }
        }

        /// `encoded` with every preserved key put back, wherever its parent
        /// object still exists and this build did not write the key itself.
        func reinserted(into encoded: Data) throws -> Data {
            guard !entries.isEmpty,
                  var root = try JSONSerialization.jsonObject(with: encoded) as? [String: Any] else { return encoded }
            for entry in entries {
                guard let value = try? JSONSerialization.jsonObject(with: entry.json, options: [.fragmentsAllowed]),
                      let updated = Self.insert(value, at: entry.path[...], in: root) else { continue }
                root = updated
            }
            return try JSONSerialization.data(withJSONObject: root,
                                              options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        }

        private static func insert(_ value: Any, at path: ArraySlice<String>, in object: [String: Any]) -> [String: Any]? {
            guard let key = path.first else { return nil }
            var object = object
            if path.count == 1 {
                // This build wrote the key: its value wins.
                guard object[key] == nil else { return nil }
                object[key] = value
                return object
            }
            guard let child = object[key] as? [String: Any],
                  let updated = insert(value, at: path.dropFirst(), in: child) else { return nil }
            object[key] = updated
            return object
        }
    }

    // MARK: Write

    /// `manifest` is written as `manifest.json` when given; the app always
    /// gives one. `preserved` is what the file this project came from held
    /// that this build could not read.
    public static func write(project: DCPProject,
                             embeddedTracks: [UUID: Track],
                             to url: URL,
                             manifest: Manifest? = nil,
                             preserved: PreservedFields = PreservedFields()) throws {
        let fm = FileManager.default
        let staging = fm.temporaryDirectory
            .appendingPathComponent("alphadcp-save-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]

        let projectData = try preserved.reinserted(into: encoder.encode(project))
        try projectData.write(to: staging.appendingPathComponent(projectEntry))
        if let manifest {
            try encoder.encode(manifest).write(to: staging.appendingPathComponent(manifestEntry))
        }

        // Embed the cue content of every embedded source. External sources
        // (.file / .mxf) contribute nothing but their path in project.json.
        for source in project.subtitleSources {
            guard case .embedded(let entry) = source.origin else { continue }
            guard let track = embeddedTracks[source.id] else {
                throw ArchiveError.message(
                    "Missing track data for embedded subtitle source \"\(source.name)\" (\(source.id)).")
            }
            let entryURL = staging.appendingPathComponent(try validatedEntry(entry))
            try fm.createDirectory(at: entryURL.deletingLastPathComponent(),
                                   withIntermediateDirectories: true)
            try encoder.encode(track).write(to: entryURL)
        }

        // Zip the *contents* of the staging dir (no parent folder) into a temp
        // file, then move it over the destination so saving is atomic-ish and
        // works whether or not the target already exists.
        let tempZip = fm.temporaryDirectory
            .appendingPathComponent("alphadcp-save-\(UUID().uuidString).zip")
        defer { try? fm.removeItem(at: tempZip) }

        try runDitto(["-c", "-k", "--sequesterRsrc", staging.path, tempZip.path],
                     failure: "Could not write the project archive.")

        if fm.fileExists(atPath: url.path) { try fm.removeItem(at: url) }
        try fm.moveItem(at: tempZip, to: url)
    }

    // MARK: Read

    /// A project as opened: in the current format, with what the upgrade
    /// changed and what the next save has to carry forward.
    public struct Loaded {
        public var project: DCPProject
        public var tracks: [UUID: Track]
        /// The file's manifest, or one standing in for a file from before
        /// manifests existed (creator unknown).
        public var manifest: Manifest
        public var preserved: PreservedFields
        /// The format the file was written in, when it was older than current.
        public var upgradedFrom: Int?
        /// What the upgrade changed, in words for the Migration notes panel.
        public var notes: [String]
    }

    public static func open(from url: URL) throws -> Loaded {
        let fm = FileManager.default
        let outDir = fm.temporaryDirectory
            .appendingPathComponent("alphadcp-open-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: outDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: outDir) }

        try runDitto(["-x", "-k", url.path, outDir.path],
                     failure: "Could not read the project archive — it may be corrupt.")

        let projectURL = outDir.appendingPathComponent(projectEntry)
        guard fm.fileExists(atPath: projectURL.path) else {
            throw ArchiveError.message("This doesn't look like an AlphaDCP project (no \(projectEntry)).")
        }
        let projectData = try Data(contentsOf: projectURL)

        // Never silently accept a newer format: fields we cannot read would be
        // dropped on the next save. Checked on the raw JSON, before decoding —
        // a newer format may not decode at all, and "saved by a newer version"
        // is the message that tells the operator what to do. Mirrors
        // `DocumentFeatureRegistry` for `.alphasub`.
        if let raw = try? JSONSerialization.jsonObject(with: projectData) as? [String: Any],
           let version = raw["formatVersion"] as? Int, version > DCPProject.currentFormatVersion {
            throw ArchiveError.unsupportedFormatVersion(found: version,
                                                        supported: DCPProject.currentFormatVersion)
        }
        let decoded = try JSONDecoder().decode(DCPProject.self, from: projectData)
        guard decoded.canOpen else {
            throw ArchiveError.unsupportedFormatVersion(
                found: decoded.formatVersion,
                supported: DCPProject.currentFormatVersion)
        }

        // What this build cannot represent — measured against the project as
        // decoded, before the upgrade adds anything of its own.
        let preserved = PreservedFields.unknown(in: projectData, roundTrip: try JSONEncoder().encode(decoded))
        let manifest = (try? JSONDecoder().decode(Manifest.self,
                                                  from: Data(contentsOf: outDir.appendingPathComponent(manifestEntry))))
            ?? Manifest(formatVersion: decoded.formatVersion, createdWith: nil, lastSavedWith: nil, savedAt: nil)
        let outcome = DCPProjectUpgrader.upgrade(decoded)

        var tracks: [UUID: Track] = [:]
        for source in outcome.project.subtitleSources {
            guard case .embedded(let entry) = source.origin else { continue }
            let entryURL = outDir.appendingPathComponent(try validatedEntry(entry))
            guard fm.fileExists(atPath: entryURL.path) else {
                throw ArchiveError.message(
                    "The archive is missing the embedded subtitle track \"\(entry)\".")
            }
            tracks[source.id] = try JSONDecoder().decode(Track.self,
                                                         from: Data(contentsOf: entryURL))
        }

        return Loaded(project: outcome.project, tracks: tracks, manifest: manifest,
                      preserved: preserved, upgradedFrom: outcome.upgradedFrom, notes: outcome.notes)
    }

    /// The project and its tracks only — for callers that have no use for the
    /// manifest or the upgrade notes.
    public static func read(from url: URL) throws
        -> (project: DCPProject, tracks: [UUID: Track]) {
        let loaded = try open(from: url)
        return (loaded.project, loaded.tracks)
    }

    // MARK: Keeping the original

    /// Copies the file as it was before an upgrade to a sibling:
    /// `Film.alphadcp` → `Film (before AlphaDCP 1.2.1).alphadcp`, `label`
    /// being the part in brackets. An existing backup is never replaced — the
    /// first one is the one that matters. Returns where the backup is.
    public static func keepOriginal(of url: URL, label: String) throws -> URL {
        let stem = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension.isEmpty ? fileExtension : url.pathExtension
        let backup = url.deletingLastPathComponent().appendingPathComponent("\(stem) (\(label)).\(ext)")
        if !FileManager.default.fileExists(atPath: backup.path) {
            try FileManager.default.copyItem(at: url, to: backup)
        }
        return backup
    }

    // MARK: Entry paths

    /// The `entry` associated value is archive-relative. Refuse anything that
    /// could escape the staging directory on write or read outside the
    /// extraction directory on open.
    private static func validatedEntry(_ entry: String) throws -> String {
        let components = entry.split(separator: "/", omittingEmptySubsequences: true)
        guard !components.isEmpty, !components.contains(".."), !entry.hasPrefix("/") else {
            throw ArchiveError.message("Invalid archive entry path \"\(entry)\".")
        }
        return entry
    }

    // MARK: ditto

    private static func runDitto(_ args: [String], failure: String) throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        proc.arguments = args
        try proc.run()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else { throw ArchiveError.message(failure) }
    }
}
