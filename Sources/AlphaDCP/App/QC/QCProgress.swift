import Foundation
import AlphaSubDCPRead

// MARK: - Where a QC run has got to
//
// One QC runs three engines side by side: ClairMeta (a Python process that
// parses the package, then runs its families of checks, the longest of which
// hashes every byte of every file), our picture scan (the JPEG 2000 frames,
// all of them with deep analysis on) and two quick native passes (fonts,
// signatures). Each reports here from its own thread; the session copies the
// value to the screen a few times a second.

/// What the progress display shows: one row per stage, and the numbers the
/// overall bar and the time estimate are made from.
struct QCProgress: Equatable, Sendable {

    enum Stage: String, CaseIterable, Sendable {
        case keys, clairMeta, picture, fonts, signatures, report
    }

    enum State: Equatable, Sendable {
        case waiting, running, done
    }

    var states: [Stage: State] = Dictionary(uniqueKeysWithValues: Stage.allCases.map { ($0, .waiting) })
    /// Deep analysis: every picture frame is read, which weighs as much as
    /// the hashing.
    var deep = true

    // ClairMeta
    var parsing = false
    var packageBytes: Int64 = 0
    var fileCount = 0
    var module: String?
    var moduleIndex = 0
    var moduleCount = 0
    /// Bytes hashed per file name, so far.
    var hashed: [String: Int64] = [:]
    var hashingFile: String?
    var hashingFileDone: Int64 = 0
    var hashingFileSize: Int64 = 0

    // Picture scan
    var pictureFile: String?
    var pictureIndex = 0
    var pictureCount = 0
    var pictureFrame = 0
    var pictureFrames = 0

    func state(_ stage: Stage) -> State { states[stage] ?? .waiting }

    var hashedBytes: Int64 { hashed.values.reduce(0, +) }

    /// Files whose hash is complete.
    var filesHashed: Int { hashedFilesComplete }
    var hashedFilesComplete = 0

    /// ClairMeta's share done: the hashing by bytes (most of its time), the
    /// families of checks for the rest.
    var clairMetaFraction: Double {
        if state(.clairMeta) == .done { return 1 }
        let hash = packageBytes > 0 ? min(1, Double(hashedBytes) / Double(packageBytes)) : 0
        let modules = moduleCount > 0 ? Double(moduleIndex) / Double(moduleCount) : 0
        return 0.85 * hash + 0.15 * modules
    }

    /// The picture scan's share done, track file by track file.
    var pictureFraction: Double {
        if state(.picture) == .done { return 1 }
        guard pictureCount > 0 else { return 0 }
        let inFile = pictureFrames > 0 ? Double(pictureFrame) / Double(pictureFrames) : 0
        return min(1, (Double(pictureIndex) + inFile) / Double(pictureCount))
    }

    /// The whole run, 0 to 1. With deep analysis the picture read weighs
    /// about as much as the hashing; without it, a sample of frames is
    /// nothing next to ClairMeta.
    var fraction: Double {
        if state(.report) == .done { return 1 }
        let quick = [Stage.fonts, .signatures].filter { state($0) == .done }.count
        let core = deep
            ? 0.55 * clairMetaFraction + 0.40 * pictureFraction
            : 0.90 * clairMetaFraction + 0.05 * pictureFraction
        return min(0.99, core + 0.02 * Double(quick))
    }

    /// The bytes read so far that the time estimate is measured on.
    var bytesRead: Int64 { hashedBytes }
}

/// Collects progress from the engines' threads. The session reads `snapshot`
/// on the main actor a few times a second.
final class QCProgressSink: @unchecked Sendable {
    private var value: QCProgress
    private let lock = NSLock()

    init(deep: Bool) {
        var initial = QCProgress()
        initial.deep = deep
        value = initial
    }

    var snapshot: QCProgress {
        lock.lock(); defer { lock.unlock() }
        return value
    }

    func update(_ change: (inout QCProgress) -> Void) {
        lock.lock(); defer { lock.unlock() }
        change(&value)
    }

    func setStage(_ stage: QCProgress.Stage, _ state: QCProgress.State) {
        update { $0.states[stage] = state }
    }

    func clairMeta(_ event: ClairMetaProgress) {
        update { p in
            switch event {
            case .parsing:
                p.parsing = true
            case .parsed(let bytes, let files):
                p.parsing = false
                p.packageBytes = bytes
                p.fileCount = files
            case .module(let name, let index, let count):
                p.parsing = false
                p.module = name
                p.moduleIndex = index
                p.moduleCount = count
            case .hashing(let file, let done, let size):
                let before = p.hashed[file] ?? 0
                p.hashed[file] = max(before, done)
                p.hashingFile = file
                p.hashingFileDone = done
                p.hashingFileSize = size
                if done >= size, before < size { p.hashedFilesComplete += 1 }
            }
        }
    }

    func picture(file: String, index: Int, count: Int, frame: Int, frames: Int) {
        update { p in
            p.pictureFile = file
            p.pictureIndex = index
            p.pictureCount = count
            p.pictureFrame = frame
            p.pictureFrames = frames
        }
    }
}

/// The time left, from how fast the run has been going. Smoothed so the
/// estimate does not jump with every block read, and silent until there is
/// enough to go on.
struct QCTimeEstimate: Equatable {
    private(set) var remaining: TimeInterval?
    /// Bytes per second, hashed, over the last few seconds.
    private(set) var throughput: Double?
    private var samples: [(time: TimeInterval, bytes: Int64)] = []

    mutating func update(elapsed: TimeInterval, fraction: Double, bytes: Int64) {
        samples.append((elapsed, bytes))
        samples.removeAll { elapsed - $0.time > 5 }
        if let first = samples.first, elapsed - first.time > 0.8, bytes > first.bytes {
            throughput = Double(bytes - first.bytes) / (elapsed - first.time)
        }
        guard elapsed > 3, fraction > 0.01, fraction < 1 else {
            if fraction >= 1 { remaining = 0 }
            return
        }
        let raw = elapsed * (1 - fraction) / fraction
        remaining = remaining.map { 0.8 * $0 + 0.2 * raw } ?? raw
    }

    static func == (a: QCTimeEstimate, b: QCTimeEstimate) -> Bool {
        a.remaining == b.remaining && a.throughput == b.throughput
    }
}
