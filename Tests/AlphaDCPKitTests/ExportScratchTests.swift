import XCTest
@testable import AlphaDCPKit
import AlphaSubCore

/// A killed export's scratch is swept at the next launch; a finished one's
/// is already gone and forgotten; a folder on an unmounted drive waits.
final class ExportScratchTests: XCTestCase {
    private var root: URL!
    private var defaults: UserDefaults!
    private let suite = "ExportScratchTests"

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("scratch-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
        defaults.removePersistentDomain(forName: suite)
    }

    private func dir(_ name: String) throws -> URL {
        let url = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func fill(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try Data(count: 4096).write(to: url.appendingPathComponent("00000001.j2c"))
    }

    func testAReleasedFolderIsGoneAndForgotten() throws {
        let destination = try dir("dest")
        let scratch = ExportScratch.make(in: destination, defaults: defaults)
        try fill(scratch)
        ExportScratch.release(scratch, defaults: defaults)
        XCTAssertFalse(FileManager.default.fileExists(atPath: scratch.path))
        XCTAssertEqual(defaults.stringArray(forKey: ExportScratch.defaultsKey), [])
    }

    func testAKilledExportsFolderIsSweptAtLaunch() throws {
        let destination = try dir("dest")
        let scratch = ExportScratch.make(in: destination, defaults: defaults)
        try fill(scratch)
        let keeper = destination.appendingPathComponent("Film_FTR.dcp")
        try fill(keeper)
        // No release: the app was killed.
        let freed = ExportScratch.sweepOrphans(temporary: try dir("tmp"), previewCaches: [], defaults: defaults)
        XCTAssertGreaterThan(freed, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: scratch.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: keeper.path), "the package is not scratch")
        XCTAssertEqual(defaults.stringArray(forKey: ExportScratch.defaultsKey), [])
    }

    func testAFolderOnAnUnmountedDriveWaits() throws {
        let gone = root.appendingPathComponent("Volumes/Shuttle", isDirectory: true)
        let scratch = ExportScratch.make(in: gone, defaults: defaults)
        ExportScratch.sweepOrphans(temporary: try dir("tmp"), previewCaches: [], defaults: defaults)
        XCTAssertEqual(defaults.stringArray(forKey: ExportScratch.defaultsKey), [scratch.path])
    }

    func testStraysInTheTempFolderAndPreviewCacheGo() throws {
        let tmp = try dir("tmp")
        let ours = tmp.appendingPathComponent("AlphaDCP-sources-OLD")
        let freshShared = tmp.appendingPathComponent("alphasub-dcpwrite-NOW")
        let unrelated = tmp.appendingPathComponent("com.apple.something")
        for url in [ours, freshShared, unrelated] { try fill(url) }
        let cache = try dir("preview")
        let prep = cache.appendingPathComponent("prep-X")
        try fill(prep)
        let partial = cache.appendingPathComponent("abc.partial")
        try Data(count: 10).write(to: partial)
        let finished = cache.appendingPathComponent("abc.mxf")
        try Data(count: 10).write(to: finished)

        ExportScratch.sweepOrphans(temporary: tmp, previewCaches: [cache], defaultPreviewCache: cache,
                                   defaults: defaults)

        let fm = FileManager.default
        XCTAssertFalse(fm.fileExists(atPath: ours.path))
        XCTAssertTrue(fm.fileExists(atPath: freshShared.path), "AlphaSUB may be writing it right now")
        XCTAssertTrue(fm.fileExists(atPath: unrelated.path))
        XCTAssertFalse(fm.fileExists(atPath: prep.path))
        XCTAssertFalse(fm.fileExists(atPath: partial.path))
        XCTAssertTrue(fm.fileExists(atPath: finished.path), "a finished preview is a cache, not scratch")
    }

    /// A finished preview is a cache, and a cache has limits: one unused for
    /// two weeks goes, one played yesterday stays however old it is, and an
    /// interrupted one is left for `sweepOrphans`.
    func testOldPreviewsAgeOutAndRecentOnesStay() throws {
        let cache = try dir("previews")
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        func preview(_ name: String, ageDays: Double) throws -> URL {
            let url = cache.appendingPathComponent(name)
            try Data(count: 4096).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-ageDays * 86_400)],
                                                  ofItemAtPath: url.path)
            return url
        }
        let stale = try preview(Self.previewName(), ageDays: 30)
        let played = try preview(Self.previewName(), ageDays: 1)
        let partial = try preview("cccc.partial", ageDays: 30)
        DCPSourcePreview.sweep(cache: cache, now: now)
        XCTAssertFalse(fm.fileExists(atPath: stale.path))
        XCTAssertTrue(fm.fileExists(atPath: played.path))
        XCTAssertTrue(fm.fileExists(atPath: partial.path), "scratch is sweepOrphans's, at launch only")
    }

    /// Settings ▸ Clear Caches empties both caches whatever their age, but
    /// not what is being written right now, nor scratch.
    func testClearCachesEmptiesBothButSparesWorkInProgress() throws {
        let previews = try dir("previews")
        let media = try dir("media")
        let temp = try dir("temp")
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        func file(_ url: URL, ageSeconds: Double) throws -> URL {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(count: 4096).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-ageSeconds)],
                                                  ofItemAtPath: url.path)
            return url
        }
        let preview = try file(previews.appendingPathComponent(Self.previewName()), ageSeconds: 3_600)
        let partial = try file(previews.appendingPathComponent("bbbb.partial"), ageSeconds: 3_600)
        let wav = try file(media.appendingPathComponent("c1/audio-stereo-abc.wav"), ageSeconds: 3_600)
        let extracting = try file(media.appendingPathComponent("c2/audio-stereo.raw"), ageSeconds: 10)
        XCTAssertGreaterThan(ExportScratch.cacheSize(previewCaches: [previews], mediaCache: media), 0)

        let freed = ExportScratch.clearCaches(temporary: temp, previewCaches: [previews], mediaCache: media, now: now)
        XCTAssertGreaterThan(freed, 0)
        XCTAssertFalse(fm.fileExists(atPath: preview.path))
        XCTAssertFalse(fm.fileExists(atPath: wav.path))
        XCTAssertTrue(fm.fileExists(atPath: partial.path), "scratch is sweepOrphans's")
        XCTAssertTrue(fm.fileExists(atPath: extracting.path), "an extraction running now")
    }

    private var fm: FileManager { .default }

    /// A name `DCPSourcePreview` gives a preview: source id and digest.
    static func previewName() -> String {
        "\(UUID().uuidString.lowercased())-0123456789abcdef.mxf"
    }
}
