import Foundation

// MARK: - Where an export's package folders go
//
// The writer makes `<destination>/<package name>` and writes into it whether
// or not it was already there. An export aimed at a destination that already
// held a folder of that name therefore wrote INTO somebody's package with no
// question asked — and when it was cancelled, the queue (rightly) refused to
// remove a folder the job had not made, so a partial multi-gigabyte MXF was
// left inside it.
//
// The answer is to never start such a job: a name that is taken is replaced,
// with the operator's agreement, by the next free one beside it — "Film",
// "Film 2", "Film 3". The job then works in a folder it creates, which is
// exactly the folder `DCPJobQueue.Cancellation` knows how to clean up.
//
// A folder of that name that is there and EMPTY is the one case written into
// as it stands: nothing in it can be mixed with or lost. The job takes it over
// through the same claim (`emptyFolderLeftovers` is the one definition of
// "empty" both sides use), so a cancel empties it again and leaves the folder.
//
// Pure decisions over the names; the alert is the app's.

public enum DCPExportDestination {

    /// One package of an export whose name is taken, and the name offered
    /// in its place.
    public struct Rename: Equatable, Sendable {
        public let original: String
        public let replacement: String
        /// False when nothing is on disk yet and the name is taken by an
        /// export still in the queue.
        public let existsOnDisk: Bool

        public init(original: String, replacement: String, existsOnDisk: Bool) {
            self.original = original
            self.replacement = replacement
            self.existsOnDisk = existsOnDisk
        }
    }

    /// What the Finder leaves in any folder it has shown. A folder holding
    /// nothing else is empty for every purpose here.
    public static let finderLeftovers: Set<String> = [".DS_Store"]

    /// The DCP package `directory` is, or sits inside: the nearest folder,
    /// from `directory` upwards, that holds an asset map. Exporting there
    /// would put a new package inside an existing one — the open panel
    /// reopens where the last import was, which is exactly that folder, and
    /// "Export Here" is one click.
    public static func enclosingPackage(of directory: URL,
                                        fileManager: FileManager = .default) -> URL? {
        var folder = directory.standardizedFileURL
        for _ in 0..<4 {
            for name in ["ASSETMAP.xml", "ASSETMAP"] {
                if fileManager.fileExists(atPath: folder.appendingPathComponent(name).path) {
                    return folder
                }
            }
            let parent = folder.deletingLastPathComponent()
            if parent.path == folder.path { break }
            folder = parent
        }
        return nil
    }

    /// What `folder` holds, when it is a folder that is there and empty —
    /// nothing, or only `finderLeftovers`. Nil for anything else: nothing at
    /// that path, a file, a folder holding anything, or one that cannot be
    /// listed (not being able to look is no reason to write).
    ///
    /// One listing answers both "is it empty?" and "what was in it?", so a job
    /// that takes the folder over knows exactly what was there before it.
    public static func emptyFolderLeftovers(at folder: URL,
                                            fileManager: FileManager = .default) -> [String]? {
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: folder.path, isDirectory: &isDirectory),
              isDirectory.boolValue,
              let contents = try? fileManager.contentsOfDirectory(atPath: folder.path),
              contents.allSatisfy(finderLeftovers.contains) else { return nil }
        return contents
    }

    /// Whether writing a package to `folder` would write into something that
    /// is already there: a folder holding anything, or a file of that name.
    ///
    /// An EMPTY folder is not occupied — there is nothing in it to mix with
    /// or to lose. Neither is one holding only `.DS_Store`, which the Finder
    /// leaves in any folder it has shown. A folder that cannot be listed is
    /// treated as occupied: not being able to look is no reason to write.
    public static func isOccupied(_ folder: URL,
                                  fileManager: FileManager = .default) -> Bool {
        guard fileManager.fileExists(atPath: folder.path) else { return false }
        return emptyFolderLeftovers(at: folder, fileManager: fileManager) == nil
    }

    /// The first of `name`, `name 2`, `name 3`… that is free: nothing at all
    /// at that path in `directory` (an empty folder is still somebody's), and
    /// not among `taken` — compared without regard to case, as the default
    /// macOS volume does.
    public static func freeName(for name: String, in directory: URL,
                                avoiding taken: Set<String> = [],
                                fileManager: FileManager = .default) -> String {
        let avoided = Set(taken.map { $0.lowercased() })
        func isFree(_ candidate: String) -> Bool {
            !avoided.contains(candidate.lowercased())
                && !fileManager.fileExists(
                    atPath: directory.appendingPathComponent(candidate).path)
        }
        var number = 2
        while true {
            let candidate = "\(name) \(number)"
            if isFree(candidate) { return candidate }
            number += 1
        }
    }

    /// What an export of several packages into one destination comes to.
    public struct Resolution: Equatable, Sendable {
        /// The folder name to write each package under, in the order given.
        public let names: [String]
        /// The ones that changed. Empty when every name can be written as it is.
        public let renames: [Rename]
    }

    /// The names an export of `names` into `directory` can be written under.
    ///
    /// - Parameter reserved: package folders in `directory` that exports
    ///   still in the queue are going to write. They are not on disk yet, and
    ///   a second export of the same name would land in the first one's folder.
    ///
    /// The replacements are distinct from each other, from every name of this
    /// export that keeps its own, and from `reserved`.
    public static func resolve(names: [String], in directory: URL,
                               reserved: Set<String> = [],
                               fileManager: FileManager = .default) -> Resolution {
        let reservedLower = Set(reserved.map { $0.lowercased() })
        var taken = reserved.union(names)
        var final: [String] = []
        var renames: [Rename] = []
        var seen = Set<String>()
        for name in names {
            let onDisk = isOccupied(directory.appendingPathComponent(name),
                                    fileManager: fileManager)
            let queued = reservedLower.contains(name.lowercased())
            // The same name twice in one export: the second would be written
            // into the first one's folder, whatever the disk says.
            let repeated = !seen.insert(name.lowercased()).inserted
            guard onDisk || queued || repeated else {
                final.append(name)
                continue
            }
            let replacement = freeName(for: name, in: directory, avoiding: taken,
                                       fileManager: fileManager)
            taken.insert(replacement)
            final.append(replacement)
            renames.append(Rename(original: name, replacement: replacement, existsOnDisk: onDisk))
        }
        return Resolution(names: final, renames: renames)
    }
}
