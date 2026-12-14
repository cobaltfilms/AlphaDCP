import Foundation
import CryptoKit
import IOKit

// MARK: - Which station made a change
//
// Every record carries the station that last changed it, and the sync leans
// on that name for more than explanations: a version is "already seen" by
// another when that station's entry in its `seen` covers it, the tiebreak
// between two versions stamped in the same second compares stations, and a
// station's backups are told from the others' by the name in the file.
//
// The Mac's name, as set in System Settings ▸ Sharing, is not unique enough
// for any of that. Two offices both have a "Mac Studio"; a facility images its
// stations from one master and every one of them is "Booth". Two stations
// sharing a name would read each other's concurrent edits as their own
// earlier ones, drop them without a trace, and prune each other's backups.
//
// So a station is the Mac's name followed by an identifier made once for this
// library on this Mac and kept beside it (`Station.json`, never synced). The
// name is only there so a person reading a Conflicts/ file or a backup's name
// knows which machine it was; it is the name the Mac had when the library was
// first opened here and does not follow a later rename — the identity must
// not change under the records already stamped with it.
//
// The file also remembers which Mac wrote it, by a hash of the hardware's own
// identifier: a library carried to another Mac by Migration Assistant, or a
// disk image of a whole station, is a NEW station there and gets an
// identifier of its own, or the two machines would again be one.

public enum KeyLibraryStation {

    static let fileName = "Station.json"

    private struct Stored: Codable {
        var id: UUID
        var name: String
        /// A hash of the Mac's hardware identifier; nil when it could not be
        /// read.
        var machine: String?
    }

    /// This Mac's name as the user set it in System Settings ▸ Sharing, which
    /// is how people at a facility refer to their machines; the network host
    /// name only when there is none.
    public static let displayName: String = {
        let name = Host.current().localizedName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? ProcessInfo.processInfo.hostName : name
    }()

    /// The station that stamps the changes made to the library in `root`:
    /// "<name>-<8 hex digits>", created on first use and the same ever
    /// after on this Mac.
    public static func identifier(for root: URL, name: String = displayName,
                                  machine: String? = machineHash) -> String {
        let fm = FileManager.default
        let url = root.appendingPathComponent(fileName)
        if let data = try? Data(contentsOf: url),
           let stored = try? JSONDecoder().decode(Stored.self, from: data),
           machine == nil || stored.machine == nil || stored.machine == machine {
            return format(name: stored.name, id: stored.id)
        }
        let stored = Stored(id: UUID(), name: name, machine: machine)
        do {
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(stored).write(to: url, options: .atomic)
            return format(name: stored.name, id: stored.id)
        } catch {
            // Nowhere to keep it: the hardware decides, which is at least the
            // same every time on this Mac and different on every other.
            return format(name: name, hash: machine ?? "")
        }
    }

    static func format(name: String, id: UUID) -> String {
        "\(name)-\(id.uuidString.prefix(8))"
    }

    private static func format(name: String, hash: String) -> String {
        hash.isEmpty ? name : "\(name)-\(hash.prefix(8).uppercased())"
    }

    /// SHA-256 of the Mac's IOPlatformUUID, so the raw hardware identifier is
    /// never written into a library that backups carry to a cloud folder.
    public static let machineHash: String? = {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard let value = IORegistryEntryCreateCFProperty(service, "IOPlatformUUID" as CFString,
                                                          kCFAllocatorDefault, 0)?.takeRetainedValue() as? String
        else { return nil }
        return SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }()
}
