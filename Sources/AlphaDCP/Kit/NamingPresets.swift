import Foundation
import AlphaSubCore

// MARK: - Naming presets: a code and what it stands for
//
// The naming helper's studio, facility, custom-modifier and aspect-ratio
// fields can be filled from presets: a code, as the name writes it, and a
// description of what it stands for ("FAC — Example Mastering Lab"), as
// other mastering tools keep them.
//
// One human-readable JSON file per list, in one folder: Application Support
// by default, or a folder the operator chooses in Settings — a server share
// or a folder a sync client keeps in step — so that several stations use
// the same presets. The files are small and written whole, atomically.
//
// Two stations can edit one list between a read and a write. A write
// therefore reads the file again first and, when it changed since it was
// read, merges by code instead of overwriting: what another station added,
// changed or deleted is kept unless this station changed the same preset.
//
// Pure file work, no UI and no timers, so it is tested with temporary
// folders. When to read and write is the app's (`NamingPresetsModel`).

public struct NamingPreset: Codable, Equatable, Hashable, Sendable, Identifiable {
    /// As written in the name: `FAC`, `S-239`, `AltCut`.
    public var code: String
    /// What the code stands for — for a studio or facility preset, the name
    /// written into the CPL's Distributor or Facility metadata.
    public var description: String

    /// The code as written; for a menu of presets already `cleaned`.
    public var id: String { code }

    public init(code: String, description: String = "") {
        self.code = code
        self.description = description
    }
}

public enum NamingPresetList: String, CaseIterable, Sendable {
    case studio, facility, customModifier, aspectRatio

    /// The list's file in the presets folder.
    public var fileName: String {
        switch self {
        case .studio: return "studios.json"
        case .facility: return "facilities.json"
        case .customModifier: return "custom-modifiers.json"
        case .aspectRatio: return "aspect-ratios.json"
        }
    }

    /// Custom modifiers are written as typed — `AltCut` and `ALTCUT` are two
    /// presets. A studio, facility or aspect code is the same code in any
    /// case.
    public var codesAreCaseSensitive: Bool { self == .customModifier }
}

public enum NamingPresets {

    /// The file's layout version.
    public static let format = 1

    /// What makes two codes one preset: the code, trimmed — and, in a list
    /// whose codes are not case-sensitive, in any case.
    public static func key(_ code: String, caseSensitive: Bool = false) -> String {
        let trimmed = code.trimmingCharacters(in: .whitespaces)
        return caseSensitive ? trimmed : trimmed.uppercased()
    }

    public enum PresetError: Error, Equatable, LocalizedError {
        /// The folder is not there: an unmounted share, a disconnected disk.
        case unreachable(path: String)
        /// The folder is there, and this user may not read or write in it.
        case notPermitted(path: String)
        /// The file is not a presets file this version can read.
        case unreadable(path: String)

        public var errorDescription: String? {
            switch self {
            case .unreachable(let path):
                return String(localized: "The presets folder can't be reached: \(path)")
            case .notPermitted(let path):
                return String(localized: "You don't have permission to use the presets folder: \(path)")
            case .unreadable(let path):
                return String(localized: "\(path) is not a naming presets file this version can read.")
            }
        }
    }

    /// A folder under `/Volumes` whose volume is not mounted: what is left is
    /// an empty directory on the startup disk (a stale mount point), and
    /// reading it would say "no presets" instead of "not there".
    /// `volumeOf` gives the volume a path is on — the system's answer by
    /// default; a test gives its own.
    public static func isOnMissingVolume(_ folder: URL,
                                         volumeOf: (URL) -> URL? = Self.volume(of:)) -> Bool {
        let components = folder.standardizedFileURL.pathComponents
        guard components.count >= 3, components[0] == "/", components[1] == "Volumes" else { return false }
        let mountPoint = URL(fileURLWithPath: "/Volumes", isDirectory: true)
            .appendingPathComponent(components[2], isDirectory: true)
        // The startup disk's own entry is a link to "/".
        if mountPoint.resolvingSymlinksInPath().path != mountPoint.path { return false }
        guard let volume = volumeOf(mountPoint) else { return true }
        return volume.standardizedFileURL.path != mountPoint.standardizedFileURL.path
    }

    public static func volume(of url: URL) -> URL? {
        (try? url.resourceValues(forKeys: [.volumeURLKey]))?.volume
    }

    /// The error a file call threw, as one of these.
    static func presetError(_ error: Error, folder: URL) -> PresetError {
        let permission: Set<Int> = [CocoaError.fileReadNoPermission.rawValue,
                                    CocoaError.fileWriteNoPermission.rawValue]
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain, permission.contains(nsError.code) {
            return .notPermitted(path: folder.path)
        }
        if let posix = (nsError.userInfo[NSUnderlyingErrorKey] as? NSError),
           posix.domain == NSPOSIXErrorDomain, [Int(EACCES), Int(EPERM)].contains(posix.code) {
            return .notPermitted(path: folder.path)
        }
        return .unreachable(path: folder.path)
    }

    private struct File: Codable {
        var format: Int
        var presets: [NamingPreset]
    }

    /// The default folder: this Mac's, in Application Support.
    public static var defaultFolder: URL {
        AppPaths.applicationSupportDirectory.appendingPathComponent("Naming Presets", isDirectory: true)
    }

    // MARK: Reading

    /// One list as it is on disk. A missing file is an empty list; a
    /// missing folder is `unreachable` — for the default folder, the caller
    /// creates it before writing.
    public static func read(_ list: NamingPresetList, in folder: URL) throws -> [NamingPreset] {
        var isDirectory: ObjCBool = false
        guard !isOnMissingVolume(folder),
              FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            throw PresetError.unreachable(path: folder.path)
        }
        guard FileManager.default.isReadableFile(atPath: folder.path) else {
            throw PresetError.notPermitted(path: folder.path)
        }
        let url = folder.appendingPathComponent(list.fileName)
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let data: Data
        do { data = try Data(contentsOf: url) } catch {
            throw presetError(error, folder: folder)
        }
        guard let file = try? JSONDecoder().decode(File.self, from: data), file.format <= format else {
            throw PresetError.unreadable(path: url.path)
        }
        return cleaned(file.presets, caseSensitive: list.codesAreCaseSensitive)
    }

    // MARK: Writing

    /// Write `presets` as the list, unless the file changed on disk since
    /// `readBefore` was read: then the two are merged by code first
    /// (`merge`). Returns what was written. Atomic: a station reading at the
    /// same moment sees the old file or the new one, never half of one.
    @discardableResult
    public static func write(_ presets: [NamingPreset], to list: NamingPresetList, in folder: URL,
                             readBefore: [NamingPreset]) throws -> [NamingPreset] {
        let onDisk = try read(list, in: folder)
        let caseSensitive = list.codesAreCaseSensitive
        let result = onDisk == readBefore
            ? cleaned(presets, caseSensitive: caseSensitive)
            : merge(base: readBefore, ours: presets, theirs: onDisk, caseSensitive: caseSensitive)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(File(format: format, presets: result))
        do {
            try data.write(to: folder.appendingPathComponent(list.fileName), options: .atomic)
        } catch {
            throw presetError(error, folder: folder)
        }
        return result
    }

    /// A three-way merge by code. `base` is the list as this station read
    /// it, `ours` as this station now wants it, `theirs` as it is on disk.
    ///
    /// - A preset only one side changed takes that side's version; one both
    ///   changed takes ours (the edit being saved now).
    /// - A preset one side deleted and the other left alone is deleted.
    /// - A preset only they added is kept, after ours, in their order.
    public static func merge(base: [NamingPreset], ours: [NamingPreset],
                             theirs: [NamingPreset], caseSensitive: Bool = false) -> [NamingPreset] {
        func key(_ preset: NamingPreset) -> String { Self.key(preset.code, caseSensitive: caseSensitive) }
        func index(_ list: [NamingPreset]) -> [String: NamingPreset] {
            Dictionary(list.map { (key($0), $0) }, uniquingKeysWith: { first, _ in first })
        }
        let baseByKey = index(base), theirsByKey = index(theirs)
        var result: [NamingPreset] = []
        for preset in ours {
            let original = baseByKey[key(preset)]
            switch (original, theirsByKey[key(preset)]) {
            case (nil, _):
                result.append(preset)                          // ours is new
            case (let original?, nil):
                // They deleted it; kept only if we changed it since.
                if preset != original { result.append(preset) }
            case (let original?, let their?):
                result.append(preset == original ? their : preset)
            }
        }
        let ourKeys = Set(ours.map(key))
        for preset in theirs where !ourKeys.contains(key(preset)) {
            if let original = baseByKey[key(preset)] {
                // We deleted it; kept only if they changed it since.
                if preset != original { result.append(preset) }
            } else {
                result.append(preset)                          // theirs is new
            }
        }
        return cleaned(result, caseSensitive: caseSensitive)
    }

    /// Codes trimmed, empty ones dropped, one preset per code (the first).
    public static func cleaned(_ presets: [NamingPreset], caseSensitive: Bool = false) -> [NamingPreset] {
        var seen = Set<String>()
        var result: [NamingPreset] = []
        for var preset in presets {
            preset.code = preset.code.trimmingCharacters(in: .whitespaces)
            preset.description = preset.description.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !preset.code.isEmpty,
                  seen.insert(key(preset.code, caseSensitive: caseSensitive)).inserted else { continue }
            result.append(preset)
        }
        return result
    }

    /// The preset whose code is `code` — in any case unless `caseSensitive`.
    public static func preset(_ code: String, in presets: [NamingPreset],
                              caseSensitive: Bool = false) -> NamingPreset? {
        let wanted = key(code, caseSensitive: caseSensitive)
        return presets.first { key($0.code, caseSensitive: caseSensitive) == wanted }
    }
}
