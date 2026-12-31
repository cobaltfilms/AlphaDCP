import Foundation
import AVFoundation
import AlphaSubDCPRead
import AlphaSubDCPNaming
import AlphaSubDCPWrite

// MARK: - Turning sources into essence, right before the package is written
//
// The package writer knows track files and nothing else. So a composition
// whose reels name sources (see DCPSoundSource) is materialised first: every
// source-backed slot gets a track file written into scratch for EXACTLY its
// span — the slot's entry point is where in the source it starts, its duration
// how long — carrying the slot's own AssetUUID, and the composition handed to
// the writer points at those files. From there it is an ordinary copy or
// rewrap, hashed, labelled and validated like any other sound.
//
// One reel, one file, one span: a source placed on reel 2 is written for reel
// 2 and nowhere else. (The model this replaced wrote one project-wide routing
// into every reel without sound, which put the opening's stems on the feature
// reel too.)
//
// Picture sources are the next kind: a video file encoded to JPEG 2000 with
// its colour interpretation, materialised here the same way.

public enum DCPSourceMaterializer {

    public enum MaterializeError: LocalizedError, Equatable {
        case missingSource(reel: Int)
        /// A reel's picture names a source the project no longer has. It
        /// was said with `missingSource`, whose sentence speaks of the sound.
        case missingPictureSource(reel: Int)
        case nothingToWrite(reel: Int, name: String)
        case sourceTooShort(reel: Int, name: String, needed: Int, available: Int)
        case unprepared(String)
        case missingFile(reel: Int, name: String)
        /// The picture's file is there and is not a video that can be read.
        case unreadablePicture(reel: Int, name: String)
        /// A file a reel's sound is read from is gone or cannot be read.
        case missingSoundFile(reel: Int, name: String)
        case notADCIRate(reel: Int, rate: String)
        case pictureShort(reel: Int, name: String, made: Int, needed: Int)
        case noAudio(String)
        case noSuchChannel(String, Int)
        case pictureFailed(reel: Int, name: String, reason: String)
        case notEnoughSpace(volume: String, needed: Int64, available: Int64)

        public var errorDescription: String? {
            switch self {
            case .missingSource(let reel):
                let r = "\(reel)"
                return String(localized: "Reel \(r)'s sound names a source that is no longer in the project.")
            case .missingPictureSource(let reel):
                let r = "\(reel)"
                return String(localized: "Reel \(r)'s picture names a source that is no longer in the project.")
            case .nothingToWrite(let reel, let name):
                let r = "\(reel)"
                return String(localized: "Reel \(r)'s sound source “\(name)” has no file to write from.")
            case .sourceTooShort(let reel, let name, let needed, let available):
                let reelText = "\(reel)", neededText = "\(needed)", availableText = "\(available)"
                return String(localized: "Reel \(reelText) needs frames up to \(neededText) of “\(name)”, which has \(availableText). A short source is never padded with silence.")
            case .unprepared(let path):
                let name = URL(fileURLWithPath: path).lastPathComponent
                return String(localized: "Could not prepare “\(name)” for wrapping.")
            case .missingFile(let reel, let name):
                let r = "\(reel)"
                return String(localized: "Reel \(r)'s picture “\(name)” is not on disk any more.")
            case .unreadablePicture(let reel, let name):
                let r = "\(reel)"
                return String(localized: "Reel \(r)'s picture “\(name)” cannot be read as a video.")
            case .missingSoundFile(let reel, let name):
                let r = "\(reel)"
                return String(localized: "Reel \(r)'s sound is read from “\(name)”, which is not on disk any more or cannot be read.")
            case .notADCIRate(let reel, let rate):
                let r = "\(reel)"
                return String(localized: "Reel \(r)'s picture would be made at \(rate) fps, which DCI does not allow — set the composition to 24, 25, 30, 48, 50 or 60.")
            case .pictureShort(let reel, let name, let made, let needed):
                let reelText = "\(reel)", madeText = "\(made)", neededText = "\(needed)"
                return String(localized: "Reel \(reelText) needs \(neededText) frames of “\(name)” and the video gave \(madeText). A picture is never padded.")
            case .noAudio(let name):
                return String(localized: "“\(name)” has no sound to read.")
            case .pictureFailed(let reel, let name, let reason):
                let reelText = "\(reel)"
                return String(localized: "Reel \(reelText) picture from “\(name)” failed: \(reason)")
            case .notEnoughSpace(let volume, let needed, let available):
                let neededText = ByteCountFormatter.string(fromByteCount: needed, countStyle: .file)
                let availableText = ByteCountFormatter.string(fromByteCount: available, countStyle: .file)
                return String(localized: "This export needs about \(neededText) on “\(volume)” while it runs, and \(availableText) is free. Export to a drive with more room, or lower the picture data rate.")
            case .noSuchChannel(let name, let channel):
                let channelText = "\(channel)"
                return String(localized: "“\(name)” has no audio channel \(channelText).")
            }
        }
    }

    /// The data rate one linked picture is encoded at, in bits per second:
    /// the rate chosen in the project, or with none chosen the default of
    /// that picture's own container. What the encoder is given and what the
    /// space estimate counts — one function, so the two cannot part.
    public static func pictureBitRate(of source: DCPPictureSource, in project: DCPProject) -> Int {
        project.packaging.pictureBitRate(for: source.container)
    }

    /// Whether any reel of `composition` names a source.
    public static func needsMaterializing(_ composition: DCPComposition?) -> Bool {
        composition?.reels.contains { $0.soundSourceID != nil || $0.pictureSourceID != nil } == true
    }

    /// Conformed sources and the WAVs pulled out of videos, kept across reels
    /// and across the sound and preview writers, so each is done once.
    public final class SourceCache {
        var writable: [String: String] = [:]
        var videoLayouts: [String: [Int]] = [:]
        /// Video path → audio track index → one mono WAV per channel.
        var videoTracks: [String: [Int: [URL]]] = [:]
        /// Sound MXF path → one mono WAV per channel.
        var soundMXFChannels: [String: [URL]] = [:]
        public init() {}
    }

    /// Roughly how many bytes materialising `composition` holds on disk at
    /// its peak, and the package it feeds after it. A 100-minute feature at
    /// 120 Mb/s is about 90 GB of picture; the export used to find out it did
    /// not fit by failing an hour in (2026-10-04).
    ///
    /// - Picture: one copy. The J2K frames are deleted as they are wrapped,
    ///   so the frames and the MXF never both exist in full.
    /// - Sound: two. The WAVs read out of a video stay until the export ends,
    ///   beside the MXF made from them.
    /// - The package: one more of each when the MXFs are rewrapped, or when
    ///   the destination cannot clone (exFAT, HFS+); a copy onto APFS is a
    ///   clone and costs nothing.
    public static func estimatedBytes(for composition: DCPComposition, in project: DCPProject,
                                      rewrap: Bool, destinationClones: Bool = true) -> Int64 {
        var picture: Double = 0
        var sound: Double = 0
        for reel in composition.reels {
            if let ref = reel.picture, let id = reel.pictureSourceID, ref.editRateNum > 0 {
                let seconds = Double(ref.duration) * Double(ref.editRateDen) / Double(ref.editRateNum)
                // A source the project no longer has is refused before this
                // matters; counted as 4K, the larger of the two.
                let source = project.pictureSources?.first(where: { $0.id == id })
                let bitRate = source.map { pictureBitRate(of: $0, in: project) }
                    ?? project.packaging.pictureBitRate(for: .k4)
                picture += seconds * Double(bitRate) / 8
            }
            if let ref = reel.sound, let id = reel.soundSourceID, ref.editRateNum > 0,
               let source = project.soundSources?.first(where: { $0.id == id }),
               let plan = project.soundWrapPlan(for: source.routing,
                                                editRateNum: ref.editRateNum, editRateDen: ref.editRateDen) {
                let seconds = Double(ref.duration) * Double(ref.editRateDen) / Double(ref.editRateNum)
                sound += seconds * 48000 * 3 * Double(plan.channels.count)
            }
        }
        let packageCopy: Double = (rewrap || !destinationClones) ? 1 : 0
        let total = picture * (1 + packageCopy) + sound * (2 + packageCopy)
        // A little margin for the frame being encoded, the manifests and the
        // rest of the package.
        return Int64(total * 1.03)
    }

    /// Whether the volume holding `url` clones files instead of copying them.
    public static func volumeClones(at url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.volumeSupportsFileCloningKey]))?.volumeSupportsFileCloning ?? false
    }

    /// Free space on the volume holding `url`, as the system counts it for a
    /// job the user asked for. Nil when nothing is known: an unknown never
    /// blocks an export.
    public static func availableBytes(at url: URL) -> Int64? {
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey,
                                                       .volumeAvailableCapacityKey])
        return availableBytes(importantUsage: values?.volumeAvailableCapacityForImportantUsage,
                              plain: values?.volumeAvailableCapacity)
    }

    /// The "important usage" figure counts what the system would purge for a
    /// job the user asked for, so on a local APFS disk it is the right one.
    /// But a network share answers it with 0 — on the office NAS (SMB), 0 for
    /// a volume with 108 TB free (2026-12-04), so every video export to the
    /// NAS was refused for "Zero KB free". Zero there means "not computed":
    /// the volume's plain free space (what `df` shows) is used instead.
    static func availableBytes(importantUsage: Int64?, plain: Int?) -> Int64? {
        if let importantUsage, importantUsage > 0 { return importantUsage }
        return plain.map(Int64.init)
    }

    /// What stops an export before it starts, where `warnings` only says: a
    /// reel naming a source the project no longer has, and a linked file that
    /// is gone or cannot be opened. Each was found when its reel's turn came
    /// — on a feature, after the reels before it had been encoded in full —
    /// and `warnings` is shown with the result, which a failed job never has.
    ///
    /// One line a file, at the first reel that reads it. `opens` says whether
    /// a file that is there is a video that can be read.
    public static func blockers(for compositions: [DCPComposition], in project: DCPProject,
                                opens: (URL) -> Bool = canOpenVideo) -> [String] {
        let fm = FileManager.default
        var found: [String] = []
        // A file is looked at once as a picture and once as a sound — a
        // video that is fine as reel 1's sound still has to open as reel 2's
        // picture — and said once, whichever it failed as.
        var picturesSeen = Set<String>(), soundsSeen = Set<String>(), said = Set<String>()
        func add(_ error: MaterializeError) {
            let line = error.localizedDescription
            if !found.contains(line) { found.append(line) }
        }
        for composition in compositions {
            for (index, reel) in composition.reels.enumerated() {
                if let ref = reel.picture, let id = ref.sourceTrackID {
                    if let source = project.pictureSources?.first(where: { $0.id == id }) {
                        if picturesSeen.insert(source.path).inserted, !said.contains(source.path) {
                            if !fm.fileExists(atPath: source.path) {
                                add(.missingFile(reel: index + 1, name: source.name))
                                said.insert(source.path)
                            } else if !fm.isReadableFile(atPath: source.path)
                                        || !opens(URL(fileURLWithPath: source.path)) {
                                add(.unreadablePicture(reel: index + 1, name: source.name))
                                said.insert(source.path)
                            }
                        }
                    } else {
                        add(.missingPictureSource(reel: index + 1))
                    }
                }
                if let ref = reel.sound, let id = ref.sourceTrackID {
                    if let source = project.soundSources?.first(where: { $0.id == id }) {
                        // The files the writer reads, and no others: a slot
                        // the layout does not use, an optional channel that
                        // is off and a channel set to silence are written
                        // silent whatever is stored in them.
                        let paths = Set(source.routing.containerChannels(for: project.profile)
                            .filter { !$0.isSilence }.compactMap(\.sourcePath)).sorted()
                        for path in paths where soundsSeen.insert(path).inserted && !said.contains(path)
                            && !fm.isReadableFile(atPath: path) {
                            add(.missingSoundFile(reel: index + 1,
                                                  name: URL(fileURLWithPath: path).lastPathComponent))
                            said.insert(path)
                        }
                    } else {
                        add(.missingSource(reel: index + 1))
                    }
                }
            }
        }
        return found
    }

    /// `blockers`, asked off the calling thread and waited for no longer
    /// than `limit` seconds. Export asks from the main thread, and a file on
    /// a share that has gone away answers after minutes: the window must not
    /// freeze for as long. No answer in time is no refusal — the export then
    /// finds the file when its reel's turn comes, as it always did.
    public static func blockers(for compositions: [DCPComposition], in project: DCPProject,
                                within limit: TimeInterval,
                                opens: @escaping @Sendable (URL) -> Bool = canOpenVideo) -> [String] {
        final class Answer: @unchecked Sendable {
            private let lock = NSLock()
            private var lines: [String] = []
            func set(_ value: [String]) { lock.lock(); lines = value; lock.unlock() }
            var value: [String] { lock.lock(); defer { lock.unlock() }; return lines }
        }
        let answer = Answer()
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            answer.set(blockers(for: compositions, in: project, opens: opens))
            done.signal()
        }
        return done.wait(timeout: .now() + limit) == .success ? answer.value : []
    }

    /// Whether `url` holds a video track AVFoundation can find — what the
    /// encoder reads it with.
    public static func canOpenVideo(_ url: URL) -> Bool {
        !AVURLAsset(url: url).tracks(withMediaType: .video).isEmpty
    }

    /// What to say before an export starts rather than fail during it: a slot
    /// naming a source that is gone, a span past the end of its source, and
    /// reels whose sources have different channel layouts (the layout stays
    /// constant across a composition — RDD 52 §10.3.1).
    public static func warnings(for composition: DCPComposition, in project: DCPProject) -> [String] {
        var found: [String] = []
        var layouts: [DCPSoundfieldGroup] = []
        for (index, reel) in composition.reels.enumerated() {
            guard let ref = reel.sound, let id = ref.sourceTrackID else { continue }
            guard let source = project.soundSources?.first(where: { $0.id == id }) else {
                found.append(MaterializeError.missingSource(reel: index + 1).localizedDescription)
                continue
            }
            if !layouts.contains(source.layout) { layouts.append(source.layout) }
            let available = source.durationFrames(editRateNum: ref.editRateNum, editRateDen: ref.editRateDen)
            if ref.entryPoint + ref.duration > available {
                found.append(MaterializeError.sourceTooShort(
                    reel: index + 1, name: source.name,
                    needed: ref.entryPoint + ref.duration, available: available).localizedDescription)
            }
        }
        if layouts.count > 1 {
            let names = layouts.map(\.displayName).joined(separator: ", ")
            found.append(String(localized: "The reels' sound sources use different channel layouts (\(names)). A composition keeps one layout on every reel (RDD 52 §10.3.1)."))
        }
        var shapes: [String] = []
        for (index, reel) in composition.reels.enumerated() {
            guard let ref = reel.picture, let id = ref.sourceTrackID else { continue }
            let r = "\(index + 1)"
            guard let source = project.pictureSources?.first(where: { $0.id == id }) else {
                found.append(MaterializeError.missingPictureSource(reel: index + 1).localizedDescription)
                continue
            }
            if !FileManager.default.fileExists(atPath: source.path) {
                found.append(MaterializeError.missingFile(reel: index + 1, name: source.name).localizedDescription)
            }
            guard ref.editRateDen == 1, let profile = source.profile(rate: ref.editRateNum) else {
                found.append(MaterializeError.notADCIRate(reel: index + 1,
                                                          rate: "\(ref.editRateNum)/\(ref.editRateDen)").localizedDescription)
                continue
            }
            found.append(contentsOf: profile.conformanceProblems.map { String(localized: "Reel \(r): \($0)") })
            let available = source.frameCount(atRate: ref.editRateNum)
            if ref.entryPoint + ref.duration > available {
                found.append(MaterializeError.pictureShort(reel: index + 1, name: source.name,
                                                           made: max(0, available - ref.entryPoint),
                                                           needed: ref.duration).localizedDescription)
            }
            let shape = "\(profile.container.namingTag) \(profile.aspect.namingTag)"
            if !shapes.contains(shape) { shapes.append(shape) }
        }
        if shapes.count > 1 {
            found.append(String(localized: "The reels' pictures are made in different shapes (\(shapes.joined(separator: ", "))). A composition's picture keeps one container and aspect."))
        }
        return found
    }

    /// `composition` with every source-backed sound slot replaced by a track
    /// file written into `scratch` for that slot's span.
    ///
    /// `isCancelled` is asked before each reel and on every frame of an
    /// encode or a sound write; answering true stops with `CancellationError`.
    public static func materialize(_ composition: DCPComposition, project: DCPProject,
                                   scratch: URL,
                                   isCancelled: @escaping @Sendable () -> Bool = { false },
                                   progress: @escaping (String, Double) -> Void = { _, _ in }) throws -> DCPComposition {
        let backed = composition.reels.indices.filter { composition.reels[$0].soundSourceID != nil }
        let pictured = composition.reels.indices.filter { composition.reels[$0].pictureSourceID != nil }
        guard !backed.isEmpty || !pictured.isEmpty else { return composition }
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)

        var result = composition
        let steps = Double(backed.count + pictured.count)
        // Conformed and extracted once per source file, however many reels read it.
        let cache = SourceCache()
        for (step, index) in backed.enumerated() {
            if isCancelled() { throw CancellationError() }
            guard var ref = composition.reels[index].sound, let id = ref.sourceTrackID else { continue }
            guard let source = project.soundSources?.first(where: { $0.id == id }) else {
                throw MaterializeError.missingSource(reel: index + 1)
            }
            guard let plan = project.soundWrapPlan(for: source.routing,
                                                   editRateNum: ref.editRateNum,
                                                   editRateDen: ref.editRateDen) else {
                throw MaterializeError.nothingToWrite(reel: index + 1, name: source.name)
            }
            guard ref.entryPoint + ref.duration <= plan.durationFrames else {
                throw MaterializeError.sourceTooShort(reel: index + 1, name: source.name,
                                                      needed: ref.entryPoint + ref.duration,
                                                      available: plan.durationFrames)
            }
            let reelText = "\(index + 1)"
            let label = String(localized: "Reel \(reelText) sound from “\(source.name)”")
            let output = scratch.appendingPathComponent("\(ref.uuid.uuidString.lowercased())_audio.mxf")
            try writeSoundTrack(plan: plan, durationFrames: ref.duration, offsetFrames: ref.entryPoint,
                                assetUUID: ref.uuid, to: output, scratch: scratch,
                                cache: cache, isCancelled: isCancelled) { detail, within in
                progress(detail.map { "\(label) — \($0)" } ?? label,
                         (Double(step) + within) / steps)
            }
            // The file holds exactly the span, so it starts at 0 and is as long
            // as the slot. It is a plain track file from here on.
            ref.filePath = output.path
            ref.packagePath = nil
            ref.intrinsicDuration = ref.duration
            ref.entryPoint = 0
            ref.hashB64 = nil
            ref.sourceTrackID = nil
            result.reels[index].sound = ref
        }

        for (offset, index) in pictured.enumerated() {
            if isCancelled() { throw CancellationError() }
            guard var ref = composition.reels[index].picture, let id = ref.sourceTrackID else { continue }
            guard let source = project.pictureSources?.first(where: { $0.id == id }) else {
                throw MaterializeError.missingPictureSource(reel: index + 1)
            }
            guard FileManager.default.fileExists(atPath: source.path) else {
                throw MaterializeError.missingFile(reel: index + 1, name: source.name)
            }
            guard ref.editRateDen == 1, let profile = source.profile(rate: ref.editRateNum) else {
                throw MaterializeError.notADCIRate(reel: index + 1, rate: "\(ref.editRateNum)/\(ref.editRateDen)")
            }
            let output = scratch.appendingPathComponent("\(ref.uuid.uuidString.lowercased())_video.mxf")
            let request = VideoToDCPTranscoder.Request(
                source: URL(fileURLWithPath: source.path),
                profile: profile,
                sourceSpace: source.colorSpace,
                adaptation: source.adaptation,
                rateHandling: source.rateHandling == .conform ? .conform : .resample,
                sourceCrop: source.crop?.rect,
                bitRate: pictureBitRate(of: source, in: project),
                firstFrame: ref.entryPoint,
                frameCount: ref.duration,
                outputURL: output,
                assetUUID: ref.uuid,
                interOpLabels: project.profile.standard == .interop,
                scratchDirectory: scratch.appendingPathComponent("j2c-\(ref.uuid.uuidString)", isDirectory: true),
                cleanUpScratch: true)
            let reelText = "\(index + 1)"
            let label = String(localized: "Reel \(reelText) picture from “\(source.name)”")
            let step = Double(backed.count + offset)
            // Which reel and which video, not just the encoder's own words: a
            // feature's export fails an hour in, and "JPEG2000 encode failed"
            // alone does not say where to look.
            let made: VideoToDCPTranscoder.Result
            let pace = ExportPace()
            // The app does this at launch; an export run without it (tests,
            // a headless caller) must read a DNxHR master all the same.
            ProVideoFormats.register()
            do {
                made = try VideoToDCPTranscoder().run(request) { phase, done, total in
                    let within = total > 0 ? Double(done) / Double(total) : 0
                    // Encoding is the long half; wrapping is a copy.
                    let share = phase == .encoding ? within * 0.9 : 0.9 + within * 0.1
                    let detail: String
                    switch phase {
                    case .encoding:
                        let pace = pace.describe(unit: .frames, done: done, total: total)
                        detail = String(localized: "encoding \(pace)")
                    case .wrapping:
                        let countText = ExportPace.counted(unit: .frames, done: done, total: total)
                        detail = String(localized: "wrapping \(countText)")
                    }
                    progress("\(label) — \(detail)", (step + share) / steps)
                    return !isCancelled()
                }
            } catch {
                // A stopped encode is a cancellation, not a failed reel: said
                // as a failure it named a video and an encoder for something
                // the operator did on purpose.
                if isCancelled() { throw CancellationError() }
                throw MaterializeError.pictureFailed(reel: index + 1, name: source.name,
                                                     reason: error.localizedDescription)
            }
            guard made.frameCount == ref.duration else {
                throw MaterializeError.pictureShort(reel: index + 1, name: source.name,
                                                    made: made.frameCount, needed: ref.duration)
            }
            ref.filePath = output.path
            ref.packagePath = nil
            ref.intrinsicDuration = ref.duration
            ref.entryPoint = 0
            ref.hashB64 = nil
            ref.sourceTrackID = nil
            let size = profile.size
            ref.aspectRaw = "\(size.width) \(size.height)"
            ref.frameRateRaw = "\(ref.editRateNum) \(ref.editRateDen)"
            result.reels[index].picture = ref
        }
        return result
    }

    /// One sound track file from a source: `durationFrames` edit units
    /// starting `offsetFrames` into it, labelled as `plan` says. The export
    /// writes a reel's span with it; the playback preview writes the whole
    /// source — one writer, so what is heard is what ships. `writable` carries
    /// conformed sources between calls, so a file is converted once.
    static func writeSoundTrack(plan: DCPSoundWrapPlan, durationFrames: Int, offsetFrames: Int,
                                assetUUID: UUID, to output: URL, scratch: URL,
                                cache: SourceCache,
                                isCancelled: @escaping @Sendable () -> Bool = { false },
                                progress: @escaping (String?, Double) -> Void) throws {
        // A video's sound is read out first: each audio track it names becomes
        // one mono WAV per channel, and the assignment points at its own file.
        var assignments = plan.channels
        // A sound track file from an existing DCP is unwrapped the same way:
        // the writer reads WAVs only, and handed the MXF itself it stopped
        // the export with "could not be read as a WAV" (issue #53).
        let isSoundMXF: (String) -> Bool = { path in
            !DCPVideoAudio.isVideoContainer(path)
                && URL(fileURLWithPath: path).pathExtension.lowercased() == "mxf"
        }
        let fromVideo = assignments.contains {
            $0.sourcePath.map { DCPVideoAudio.isVideoContainer($0) || isSoundMXF($0) } ?? false
        }
        for (i, assignment) in assignments.enumerated() {
            guard let path = assignment.sourcePath, isSoundMXF(path) else { continue }
            let url = URL(fileURLWithPath: path)
            if cache.soundMXFChannels[path] == nil {
                let reading = String(localized: "reading the sound track file")
                progress(reading, 0)
                try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
                cache.soundMXFChannels[path] = try SMPTEMXFWriter.unwrapPCMChannels(
                    url, into: scratch, prefix: "\(UUID().uuidString)-mxf") { done, total in
                        progress(reading, total > 0 ? Double(done) / Double(total) * 0.4 : 0)
                        return !isCancelled()
                    }
            }
            guard let files = cache.soundMXFChannels[path],
                  files.indices.contains(assignment.channelInFile - 1) else {
                throw MaterializeError.noSuchChannel(url.lastPathComponent, assignment.channelInFile)
            }
            assignments[i].sourcePath = files[assignment.channelInFile - 1].path
            assignments[i].channelInFile = 1
        }
        for (i, assignment) in assignments.enumerated() {
            guard let path = assignment.sourcePath, DCPVideoAudio.isVideoContainer(path) else { continue }
            let url = URL(fileURLWithPath: path)
            if cache.videoLayouts[path] == nil {
                guard let layout = DCPVideoAudio.layout(of: url) else {
                    throw MaterializeError.noAudio(url.lastPathComponent)
                }
                cache.videoLayouts[path] = layout.channelsPerTrack
            }
            guard let located = DCPVideoAudio.locate(channel: assignment.channelInFile,
                                                     in: cache.videoLayouts[path] ?? []) else {
                throw MaterializeError.noSuchChannel(url.lastPathComponent, assignment.channelInFile)
            }
            if cache.videoTracks[path]?[located.track] == nil {
                let trackText = "\(located.track + 1)"
                let reading = String(localized: "reading the video's sound (track \(trackText))")
                progress(reading, 0)
                let files = try DCPVideoAudio.extractTrack(
                    located.track, of: url, into: scratch,
                    prefix: "\(UUID().uuidString)-track\(located.track + 1)") { within in
                    progress(reading, within * 0.4)
                }
                cache.videoTracks[path, default: [:]][located.track] = files
            }
            guard let files = cache.videoTracks[path]?[located.track],
                  files.indices.contains(located.channel - 1) else {
                throw MaterializeError.noSuchChannel(url.lastPathComponent, assignment.channelInFile)
            }
            assignments[i].sourcePath = files[located.channel - 1].path
            assignments[i].channelInFile = 1
        }
        let pending = assignments.compactMap(\.sourcePath).filter { cache.writable[$0] == nil }
        if !pending.isEmpty {
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
            // Said only when a file is really converted: 48 kHz 24-bit PCM —
            // a video's own PCM included — passes through untouched.
            let prepared = try RoutedSourcePrep.prepare(sources: pending, scratch: scratch) { _ in
                progress(String(localized: "converting the sound to 48 kHz 24-bit"), 0.4)
            }
            cache.writable.merge(prepared) { old, _ in old }
        }
        // A missing entry would mean silence in place of a named source.
        let channels = try assignments.map { assignment -> SMPTEMXFWriter.RoutedChannel in
            guard let path = assignment.sourcePath else { return .silence }
            guard let resolved = cache.writable[path] else { throw MaterializeError.unprepared(path) }
            return SMPTEMXFWriter.RoutedChannel(sourcePath: resolved,
                                                channelInFile: assignment.channelInFile)
        }
        try? FileManager.default.removeItem(at: output)
        if isCancelled() { throw CancellationError() }
        try SMPTEMXFWriter.writeRoutedSound(
            channels: channels,
            editRateNum: plan.editRateNum, editRateDen: plan.editRateDen,
            durationFrames: durationFrames,
            sourceOffsetFrames: offsetFrames,
            interOpLabels: plan.interOpLabels,
            assetUUID: assetUUID,
            mcaConfig: plan.mcaConfig,
            channelConfig: plan.channelConfig,
            to: output) { done, total in
                // The video read-out and the conversion took the first 40 %
                // when they ran; a plain WAV goes straight to the writer.
                let within = total > 0 ? Double(done) / Double(total) : 0
                let countText = ExportPace.counted(unit: .frames, done: done, total: total)
                progress(String(localized: "writing \(countText)"), fromVideo ? 0.4 + within * 0.6 : within)
                return !isCancelled()
            }
    }

    /// The request's source composition, materialised. A Version File
    /// references the OV's essence and authors none, so it is left alone.
    public static func materialize(request: inout DCPPackageWriter.Request, project: DCPProject,
                                   scratch: URL,
                                   isCancelled: @escaping @Sendable () -> Bool = { false },
                                   progress: @escaping (String, Double) -> Void = { _, _ in }) throws {
        guard request.mediaMode != .reference,
              let composition = request.sourceComposition,
              needsMaterializing(composition) else { return }
        request.sourceComposition = try materialize(composition, project: project,
                                                    scratch: scratch, isCancelled: isCancelled,
                                                    progress: progress)
    }
}
