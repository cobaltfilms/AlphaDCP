import Foundation
import AlphaSubCore
import AlphaSubProjectIO
import AlphaSubDCPRead

// MARK: - Handing a subtitle track to AlphaSUB and taking the corrections back
//
// AlphaDCP can tell you a spot is thirteen frames long. It cannot fix it:
// fixing it means a subtitle editor, and that is the other application.
// Reporting a problem you have no way to act on is only half a feature, so
// right-clicking a subtitle in AlphaDCP opens it in AlphaSUB — and the
// corrections come back while you work, not when you remember to re-import.
//
// The mechanism is deliberately dull. AlphaDCP writes a one-track `.alphasub`
// project into a handoff folder, opens it in AlphaSUB, and watches the folder.
// Each ⌘S in AlphaSUB rewrites the archive; AlphaDCP reads it back and updates
// the track, which makes the findings strip recompute. No socket, no protocol,
// no second process to keep alive — and if either app is closed mid-session,
// the file on disk is still the truth.
//
// The one non-obvious rule is WHY it watches the directory rather than the
// file: `ProjectArchive.write` stages to a temp path and then does
// `removeItem` + `moveItem`, so every save replaces the inode. A watcher
// holding a file descriptor sees one delete and then goes permanently deaf —
// it would appear to work once and silently stop, which is the worst way for
// this to fail.

public enum SubtitleHandoff {

    public enum HandoffError: LocalizedError {
        case alphaSubNotInstalled
        case noCues
        case write(String)
        case readBack(String)

        public var errorDescription: String? {
            switch self {
            case .alphaSubNotInstalled:
                return String(localized: "AlphaSUB is not installed on this Mac.")
            case .noCues:
                return String(localized: "That subtitle source has no cues loaded to edit.")
            case .write(let detail):
                return String(localized: "Could not prepare the track for AlphaSUB: \(detail)")
            case .readBack(let detail):
                return String(localized: "Could not read the corrected track back: \(detail)")
            }
        }
    }

    /// Bundle identifier of the AlphaSUB application.
    ///
    /// The legacy `com.alphasub.app`, not `be.cobaltfilms.*` like everything
    /// newer: changing it would break the updater, the keychain items and the
    /// preferences of every install in the field. See the rename notes.
    public static let alphaSubBundleID = "com.alphasub.app"

    /// Where handoff projects live.
    ///
    /// Inside the shared Application Support folder, which both apps already
    /// use, rather than a temp directory: a handoff can outlive a session —
    /// someone starts a correction on Friday — and macOS may empty
    /// `/var/folders` between logins.
    public static var directory: URL {
        AppPaths.applicationSupportDirectory
            .appendingPathComponent("Handoff", isDirectory: true)
    }

    /// A stable file name per source, so re-opening the same track reuses one
    /// document instead of littering the folder with numbered copies — and so
    /// AlphaSUB's own "recent projects" list stays meaningful.
    public static func fileURL(for sourceID: UUID, name: String) -> URL {
        let safe = sanitise(name)
        return directory.appendingPathComponent(
            "\(safe.isEmpty ? "Subtitles" : safe)-\(sourceID.uuidString.prefix(8)).alphasub")
    }

    /// Strip what a file name cannot carry. Not a security measure — the name
    /// comes from our own project — just the difference between a path that
    /// works and one that quietly fails on a track called "EN/FR".
    static func sanitise(_ name: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\:?%*|\"<>")
        return name.components(separatedBy: bad).joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: Write

    /// Write `track` as a one-track AlphaSUB project and return its path.
    ///
    /// The track keeps its id: it is how the correction finds its way home.
    /// A returning archive whose track id had been regenerated would be an
    /// orphan, and the update would silently do nothing.
    /// `compositions` are the DCP reel structures to hand over with the cues,
    /// so AlphaSUB opens the package itself and the corrected spots can be
    /// checked against the picture they will run over. Correcting a spot's
    /// out-time without seeing the shot is guesswork.
    ///
    /// They go into `featureMetadata` under the two keys AlphaSUB's own
    /// project-reopen path reads, rather than into `mediaReference`. That is
    /// not a preference: `mediaReference` is the AVFoundation media, and for a
    /// DCP project AlphaSUB puts the extracted WAV there. Pointing it at a
    /// package folder gets the folder handed to AVFoundation — no picture, no
    /// audio, and not even a "media not found", because the folder exists.
    /// The composition set is what makes AlphaSUB resume Grok playback.
    ///
    /// `referenceMedia` is an ordinary movie to spot against when there is no
    /// package — a proxy, say.
    @discardableResult
    public static func write(track: Track, sourceID: UUID,
                             compositions: [DCPComposition] = [],
                             bindings: [UUID: DCPSubtitleSource.Binding] = [:],
                             referenceMedia: URL? = nil) throws -> URL {
        guard !track.subtitles.isEmpty else { throw HandoffError.noCues }
        return try write(tracks: [(track, sourceID)],
                         to: fileURL(for: sourceID, name: track.name),
                         compositions: compositions, bindings: bindings,
                         referenceMedia: referenceMedia)
    }

    /// Write several tracks as ONE AlphaSUB project — the whole package in a
    /// single editing session.
    ///
    /// A DCP has a subtitle track per reel per version, and handing each one
    /// over separately opened a document per reel: nine reels meant nine
    /// windows, and the one thing you cannot do in any of them is see the cue
    /// that runs past the end of reel 2 in the context of reel 2. Opening the
    /// package itself in AlphaSUB gives that context but no way back — which
    /// is the trade this removes.
    ///
    /// Every track keeps its source's id, which is how each correction finds
    /// its way home; `readBack(from:sourceID:)` pulls them out one at a time.
    ///
    /// `bindings` says, per source, whether its cue times are reel-local. It is
    /// stamped onto the outgoing track (see `stamped(_:binding:)`) because
    /// AlphaSUB has no `DCPSubtitleSource` — only the track crosses.
    @discardableResult
    public static func write(tracks: [(track: Track, sourceID: UUID)],
                             to url: URL,
                             compositions: [DCPComposition] = [],
                             bindings: [UUID: DCPSubtitleSource.Binding] = [:],
                             referenceMedia: URL? = nil) throws -> URL {
        let carrying = tracks.filter { !$0.track.subtitles.isEmpty }
        guard !carrying.isEmpty else { throw HandoffError.noCues }

        var document = SubtitleDocument()
        // What this handoff was written FOR, including sources whose track
        // had no cues to send. `readBack` needs it to know whether "the only
        // track in the file" may be re-homed onto an id that is not in it:
        // safe for a one-source handoff whose id was reminted, catastrophic
        // for a package handoff, where it would replace a whole reel with
        // another reel's cues. Inferring it from the track COUNT is not
        // enough — filtering empty tracks can leave a package handoff holding
        // exactly one.
        if let ids = try? JSONEncoder().encode(tracks.map(\.sourceID)) {
            var metadata = document.featureMetadata ?? [:]
            metadata[sourceSetMetadataKey] = ids
            document.featureMetadata = metadata
        }
        // Only hand over compositions whose essence is still where it says it
        // is. A reel graph pointing at MXFs that have moved makes AlphaSUB
        // take its DCP-resume branch and then fail to build a frame source —
        // which presents as a project that opens with no picture and no
        // explanation. Falling back to the plain project is the honest outcome.
        // Resolved before the tracks, because the stamp is written against the
        // very reels AlphaSUB will read it against.
        let playable = compositions.filter(essenceIsPresent)

        document.tracks = carrying.map { entry in
            let binding = bindings[entry.sourceID]
            guard entry.track.id != entry.sourceID else {
                return stamped(entry.track, binding: binding, compositions: playable)
            }
            var outgoing = Track(id: entry.sourceID, name: entry.track.name,
                                 language: entry.track.language,
                                 subtitles: entry.track.subtitles)
            outgoing.frameRate = entry.track.frameRate
            outgoing.metadata = entry.track.metadata
            return stamped(outgoing, binding: binding, compositions: playable)
        }

        if !playable.isEmpty,
           let set = try? JSONEncoder().encode(playable),
           let first = try? JSONEncoder().encode(playable[0]) {
            var metadata = document.featureMetadata ?? [:]
            metadata[DCPComposition.featureMetadataSetKey] = set
            // The singular key is what AlphaSUB actually tests for when
            // deciding to resume DCP playback; the set key carries the rest.
            metadata[DCPComposition.featureMetadataKey] = first
            document.featureMetadata = metadata
        } else if let referenceMedia {
            document.mediaReference = MediaReference(url: referenceMedia)
        }

        try FileManager.default.createDirectory(at: directory,
                                                withIntermediateDirectories: true)
        do {
            try ProjectArchive.write(document: document, waveform: nil, to: url)
        } catch {
            throw HandoffError.write(error.localizedDescription)
        }
        return url
    }

    /// The outgoing track with the source's binding written into the metadata
    /// keys AlphaSUB reads (`ReelTimebase`).
    ///
    /// AlphaSUB has no `DCPSubtitleSource`: the binding lives on the source
    /// here, and only the TRACK crosses. So it had to infer a reel-local
    /// binding from the handed-over composition's subtitle slots — and a
    /// project whose subtitles were imported as files and dragged onto reels
    /// carried nothing on the track at all, which is how reel 2's cues came to
    /// be drawn one reel-1 duration early. Saying it outright removes the
    /// inference.
    ///
    /// It is a PROJECTION of the binding, not a second opinion: the keys are
    /// removed for a composition-time source rather than left over from the
    /// track's earlier life, and the stamp coming home means nothing to this
    /// application — the export asks the source
    /// (`DCPExportPlanner.subtitleTiming`), which is what made stamping safe
    /// to do at all.
    ///
    /// Composition time needs saying OUT LOUD, which is the non-obvious half.
    /// Clearing the keys is not enough when a reel of the handed-over
    /// composition names the track: AlphaSUB reads a naming slot on an
    /// unstamped track as a foreign reel-local binding and shifts the cues.
    /// Writing the reel INDEX without the flag is the spelling it reads as
    /// "composition time, and this is the reel it feeds" — the mirror rule
    /// `ReelTimebase` is built on, and what AlphaSUB's own reel editor stamps.
    static func stamped(_ track: Track, binding: DCPSubtitleSource.Binding?,
                        compositions: [DCPComposition]) -> Track {
        var stamped = track
        switch binding {
        case .reelLocal(let compositionID, let reelIndex):
            stamped.metadata[DCPPackageReader.reelLocalMetadataKey] = "1"
            stamped.metadata[DCPPackageReader.reelIndexMetadataKey] = String(reelIndex)
            stamped.metadata[DCPPackageReader.reelCompositionMetadataKey] =
                compositionID.uuidString
        case .compositionTime:
            stamped.metadata.removeValue(forKey: DCPPackageReader.reelLocalMetadataKey)
            if let (composition, reelIndex) = firstReelNaming(track.id, in: compositions) {
                stamped.metadata[DCPPackageReader.reelIndexMetadataKey] = String(reelIndex)
                stamped.metadata[DCPPackageReader.reelCompositionMetadataKey] =
                    composition.uuidString
            } else {
                stamped.metadata.removeValue(forKey: DCPPackageReader.reelIndexMetadataKey)
                stamped.metadata.removeValue(forKey: DCPPackageReader.reelCompositionMetadataKey)
            }
        case nil:
            // The caller did not say. Leave whatever the track carries — a
            // track imported from a multi-reel package already carries the
            // reader's own stamp, and dropping it would be a regression.
            break
        }
        return stamped
    }

    /// The first reel of the handed-over compositions whose subtitle slot names
    /// this track, as (composition uuid, reel index).
    private static func firstReelNaming(_ trackID: UUID,
                                        in compositions: [DCPComposition]) -> (UUID, Int)? {
        for composition in compositions {
            for (index, reel) in composition.reels.enumerated()
            where reel.subtitle?.sourceTrackID == trackID {
                return (composition.uuid, index)
            }
        }
        return nil
    }

    /// The archive holding a whole project's subtitles. One per project, so
    /// re-opening reuses the same document rather than littering the folder —
    /// and AlphaSUB's recent-projects list keeps meaning something.
    public static func fileURL(forProject projectID: UUID, name: String) -> URL {
        let safe = sanitise(name)
        return directory.appendingPathComponent(
            "\(safe.isEmpty ? "DCP" : safe)-all-\(projectID.uuidString.prefix(8)).alphasub")
    }

    /// Whether a composition's picture essence can still be found.
    ///
    /// Only picture is required: a reel with sound missing still shows the
    /// shot, which is what the spotter needs, and refusing over a missing WAV
    /// would trade the whole feature for a nicety.
    static func essenceIsPresent(_ composition: DCPComposition) -> Bool {
        let pictures = composition.reels.compactMap(\.picture)
        guard !pictures.isEmpty else { return false }
        return pictures.allSatisfy { asset in
            guard let path = asset.filePath, !path.isEmpty else { return false }
            return FileManager.default.fileExists(atPath: path)
        }
    }

    /// `featureMetadata` key holding the source ids a handoff was written for.
    ///
    /// `featureMetadata` is the right home: AlphaSUB treats it as inert
    /// payload and carries it through a save untouched, which is exactly what
    /// a note-to-self about the handoff needs.
    public static let sourceSetMetadataKey = "alphadcp.handoff.sources"

    /// The sources a handoff archive was written for, or nil for an archive
    /// written before this was recorded.
    static func writtenForSources(_ document: SubtitleDocument) -> [UUID]? {
        guard let data = document.featureMetadata?[sourceSetMetadataKey] else { return nil }
        return try? JSONDecoder().decode([UUID].self, from: data)
    }

    // MARK: Read back

    /// Read the corrected track out of a handoff archive.
    ///
    /// Returns nil rather than throwing when the archive holds no track: a
    /// save caught mid-write is a normal event for a directory watcher, and
    /// treating it as an error would put a spurious message on screen every
    /// time someone pressed ⌘S.
    public static func readBack(from url: URL, sourceID: UUID) throws -> Track? {
        let document: SubtitleDocument
        do {
            document = try ProjectArchive.read(from: url).document
        } catch {
            throw HandoffError.readBack(error.localizedDescription)
        }
        // Match by id, and fall back to "the only track there is" ONLY for a
        // handoff that was written for a single source — where a reminted id
        // is a real case and the one track is unambiguous. In a package
        // handoff that same fallback would home reel 1's cues onto reel 4's
        // source: a silent, total replacement of a reel, arriving through the
        // feature that is supposed to be fixing things.
        let mayRehome = writtenForSources(document)?.count ?? 1 <= 1
        guard let edited = document.tracks.first(where: { $0.id == sourceID })
                ?? (mayRehome && document.tracks.count == 1 ? document.tracks.first : nil)
        else { return nil }

        // Force the id back on. Someone can legitimately add a track in
        // AlphaSUB, or re-open the file through a path that mints a new id;
        // the correction still belongs to the source it came from.
        guard edited.id != sourceID else { return edited }
        var homed = Track(id: sourceID, name: edited.name, language: edited.language,
                          subtitles: edited.subtitles)
        homed.frameRate = edited.frameRate
        homed.metadata = edited.metadata
        return homed
    }

    /// Whether the returning track differs from what we hold, cue for cue.
    ///
    /// A directory watcher fires on saves that changed nothing we care about —
    /// AlphaSUB rewrites the whole archive whether or not the cues moved — and
    /// pushing an identical track through the store would dirty the document,
    /// break undo coalescing and re-run every finding for no reason.
    public static func isMeaningfullyDifferent(_ incoming: Track, from current: Track?) -> Bool {
        guard let current else { return true }
        if incoming.subtitles.count != current.subtitles.count { return true }
        if incoming.language != current.language { return true }
        for (a, b) in zip(incoming.subtitles, current.subtitles) {
            if a.startTime != b.startTime || a.endTime != b.endTime { return true }
            if a.plainText != b.plainText { return true }
        }
        return false
    }
}

// MARK: - Watching the handoff folder

/// Fires `onChange` when anything in a directory is written, created, renamed
/// or deleted, coalescing bursts.
///
/// Watches the DIRECTORY, not the file, because a save replaces the file's
/// inode (see the note on `SubtitleHandoff`). It also debounces: one ⌘S
/// produces several events — the temp write, the unlink, the rename — and
/// acting on the first would read a path that does not exist yet.
public final class DirectoryWatcher: @unchecked Sendable {

    private let source: DispatchSourceFileSystemObject
    private let descriptor: Int32
    private let queue = DispatchQueue(label: "be.cobaltfilms.alphadcp.handoff-watch")
    private var pending: DispatchWorkItem?
    private let debounce: TimeInterval

    /// Returns nil when the directory cannot be opened, rather than trapping:
    /// a missing handoff folder should disable the feature, not crash the app.
    public init?(directory: URL, debounce: TimeInterval = 0.4,
                 onChange: @escaping @Sendable () -> Void) {
        descriptor = open(directory.path, O_EVTONLY)
        guard descriptor >= 0 else { return nil }
        self.debounce = debounce
        source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor,
            eventMask: [.write, .rename, .delete, .extend],
            queue: queue)

        source.setEventHandler { [weak self] in
            guard let self else { return }
            self.pending?.cancel()
            let work = DispatchWorkItem { onChange() }
            self.pending = work
            self.queue.asyncAfter(deadline: .now() + self.debounce, execute: work)
        }
        source.setCancelHandler { [descriptor] in close(descriptor) }
        source.resume()
    }

    deinit {
        pending?.cancel()
        source.cancel()
    }
}
