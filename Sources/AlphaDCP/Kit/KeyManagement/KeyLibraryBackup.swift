import Foundation

// MARK: - Backups of the address book
//
// A shared library is not a backup: a cinema deleted at one station is
// deleted at all of them, by design, within seconds. So the library is also
// zipped, on a schedule, into a folder of the user's choosing — typically one
// a cloud client keeps off-site — one archive per station and date, the
// oldest pruned.
//
// A restore never replaces the library. It unzips the archive beside it and
// merges it in, record by record (KeyLibrarySync.merge): what the backup has
// and the library lost comes back, and nothing added since is touched.
//
// What a backup holds is what the library holds: addresses, certificates —
// public by nature — DKDMs and history. No private key is ever in the
// library, so none is ever in a backup; the facility's signer travels by its
// own, passphrase-protected route.

public enum KeyLibraryBackup {

    public enum BackupError: Error, Equatable, LocalizedError {
        case nothingToBackUp
        case notABackup
        /// `ditto` failed; its message.
        case archiveFailed(String)

        public var errorDescription: String? {
            switch self {
            case .nothingToBackUp:
                return String(localized: "There is no key library to back up yet.")
            case .notABackup:
                return String(localized: "That file is not a Key Management backup.")
            case .archiveFailed(let message):
                let messageText = message
                return String(localized: "The backup archive could not be processed: \(messageText)")
            }
        }
    }

    static let prefix = "KeyManagement-Backup-"

    /// `KeyManagement-Backup-<station>-<yyyy-MM-dd-HHmm>.zip`, in local time
    /// — the time the person looking for "yesterday's backup" thinks in.
    public static func fileName(station: String, date: Date) -> String {
        "\(prefix)\(safeStation(station))-\(timestampFormatter.string(from: date)).zip"
    }

    /// A station name as it can appear in a file name.
    static func safeStation(_ station: String) -> String {
        let cleaned = station.map { "/:\\".contains($0) ? "-" : $0 }
        let text = String(cleaned).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? "Station" : text
    }

    private static var timestampFormatter: DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        f.dateFormat = "yyyy-MM-dd-HHmm"
        return f
    }

    /// Zips the library folder into `folder`. A backup made twice in the same
    /// minute replaces the first. The archive is built in a temporary folder
    /// and moved in whole, so a cloud client never uploads half of one.
    @discardableResult
    public static func makeBackup(of root: URL, into folder: URL, station: String,
                                  date: Date = Date()) throws -> URL {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw BackupError.nothingToBackUp
        }
        try KeyLibrarySync.checkSeparate(root, folder)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = fileName(station: station, date: date)
        let work = fm.temporaryDirectory.appendingPathComponent("KeyLibraryBackup-\(UUID().uuidString)",
                                                                isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }
        let archive = work.appendingPathComponent(name)
        try ditto(["-c", "-k", "--sequesterRsrc", "--keepParent", root.path, archive.path])
        let destination = folder.appendingPathComponent(name)
        if fm.fileExists(atPath: destination.path) {
            _ = try fm.replaceItemAt(destination, withItemAt: archive)
        } else {
            try fm.moveItem(at: archive, to: destination)
        }
        return destination
    }

    /// This station's backups in `folder`, newest first. Another station's
    /// archives — the same folder may well be shared — are not this one's to
    /// count or prune.
    public static func backups(in folder: URL, station: String) -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        let stem = prefix + safeStation(station) + "-"
        let stamped = names.compactMap { name -> (String, String)? in
            guard name.hasPrefix(stem), name.hasSuffix(".zip") else { return nil }
            let stamp = String(name.dropFirst(stem.count).dropLast(4))
            // Exactly a timestamp: "Studio" must not claim "Studio-Laptop"'s.
            guard stamp.range(of: #"^\d{4}-\d{2}-\d{2}-\d{4}$"#, options: .regularExpression) != nil else { return nil }
            return (stamp, name)
        }
        return stamped.sorted { $0.0 > $1.0 }.map { folder.appendingPathComponent($0.1) }
    }

    /// Keeps the newest `keep` of this station's backups and removes the
    /// rest. Returns what was removed.
    @discardableResult
    public static func prune(folder: URL, keep: Int, station: String) -> [URL] {
        let old = backups(in: folder, station: station).dropFirst(max(keep, 1))
        return old.filter { (try? FileManager.default.removeItem(at: $0)) != nil }
    }

    /// Unzips a backup beside the library and merges it in. Non-destructive:
    /// see `KeyLibrarySync.merge`.
    @discardableResult
    public static func restore(from zip: URL, mergingInto root: URL, station: String,
                               now: Date = Date()) throws -> KeyLibrarySync.SyncReport {
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("KeyLibraryRestore-\(UUID().uuidString)",
                                                                isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }
        try ditto(["-x", "-k", zip.path, work.path])
        guard let library = libraryFolder(in: work) else { throw BackupError.notABackup }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        return try KeyLibrarySync.merge(from: library, into: root, station: station, now: now)
    }

    /// The library inside an unzipped archive: the folder itself, or the one
    /// folder `--keepParent` put there.
    static func libraryFolder(in folder: URL) -> URL? {
        func isLibrary(_ url: URL) -> Bool {
            let fm = FileManager.default
            return fm.fileExists(atPath: url.appendingPathComponent(KeyLibraryFiles.formatFileName).path)
                || fm.fileExists(atPath: url.appendingPathComponent(KeyLibraryFiles.v1FileName).path)
                || fm.fileExists(atPath: url.appendingPathComponent(KeyLibraryRecordType.site.directoryName).path)
        }
        if isLibrary(folder) { return folder }
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
            .filter { !$0.hasPrefix(".") && $0 != "__MACOSX" }
        guard names.count == 1 else { return nil }
        let inner = folder.appendingPathComponent(names[0], isDirectory: true)
        return isLibrary(inner) ? inner : nil
    }

    private static func ditto(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = arguments
        let errors = Pipe()
        process.standardError = errors
        process.standardOutput = FileHandle.nullDevice
        do { try process.run() } catch { throw BackupError.archiveFailed(error.localizedDescription) }
        let message = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let text = String(decoding: message, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw BackupError.archiveFailed(text.isEmpty ? "ditto \(process.terminationStatus)" : text)
        }
    }
}
