import Foundation

/// An MXF that is a master — a PAD, an Avid or Resolve export (OP1a) — rather
/// than DCP essence. Every DCP track file, SMPTE or Interop, picture, sound or
/// subtitle, is OP-Atom; a master never is. So the operational pattern in the
/// header partition pack decides which door an MXF goes through: the Assets as
/// essence, or Create Picture from Video as the video it is. Before, every MXF
/// went to the Assets, where asdcp-info refused a master ("Unsupported MXF
/// Operational Pattern") that QuickTime played.
public enum MXFMaster {

    /// Reads the first 4 KB only: the partition pack is at the start of the
    /// file, and a master can be tens of gigabytes on a share.
    public static func isMaster(_ url: URL) -> Bool {
        guard url.pathExtension.lowercased() == "mxf",
              let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 4096),
              let pattern = operationalPattern(inHeader: head)
        else { return false }
        return pattern != opAtom
    }

    /// Byte 12 of the operational pattern UL: 0x10 for OP-Atom, 0x01–0x03 for
    /// the generalised OP1a…OP3c.
    static let opAtom: UInt8 = 0x10

    static func operationalPattern(inHeader head: Data) -> UInt8? {
        let bytes = [UInt8](head)
        guard bytes.count >= 16 else { return nil }
        // 06 0E 2B 34 04 01 01 vv 0D 01 02 01 — the OP UL, any version byte.
        for i in 0 ..< bytes.count - 15 where bytes[i] == 0x06 {
            if bytes[i + 1] == 0x0E, bytes[i + 2] == 0x2B, bytes[i + 3] == 0x34,
               bytes[i + 4] == 0x04, bytes[i + 5] == 0x01, bytes[i + 6] == 0x01,
               bytes[i + 8] == 0x0D, bytes[i + 9] == 0x01, bytes[i + 10] == 0x02, bytes[i + 11] == 0x01 {
                return bytes[i + 12]
            }
        }
        return nil
    }
}
