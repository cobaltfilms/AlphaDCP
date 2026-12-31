import XCTest
@testable import AlphaDCPKit
import AlphaSubCore

/// Settings ▸ General ▸ Caches (GitHub issue cobaltfilms/AlphaDCP#32): the
/// retention reaches the previews and nothing else, a chosen folder that is
/// not the one chosen falls back to the default, and nothing but files
/// AlphaDCP names is ever removed — through a link, beside foreign files, or
/// on a shared scratch volume. A private defaults suite and temporary
/// folders only — never the real caches.
final class CacheSettingsTests: XCTestCase {
    private var root: URL!
    private var defaults: UserDefaults!
    private var suiteName: String!
    private let now = Date(timeIntervalSince1970: 2_000_000_000)
    private var fm: FileManager { .default }

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("cache-settings-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        suiteName = "CacheSettingsTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDownWithError() throws {
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.appendingPathComponent("Locked").path)
        try? fm.removeItem(at: root)
        defaults.removePersistentDomain(forName: suiteName)
    }

    private func dir(_ path: String) throws -> URL {
        let url = root.appendingPathComponent(path, isDirectory: true)
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @discardableResult
    private func file(_ url: URL, ageDays: Double) throws -> URL {
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(count: 4096).write(to: url)
        try fm.setAttributes([.modificationDate: now.addingTimeInterval(-ageDays * 86_400)], ofItemAtPath: url.path)
        return url
    }

    @discardableResult
    private func folder(_ url: URL, ageDays: Double) throws -> URL {
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        try fm.setAttributes([.modificationDate: now.addingTimeInterval(-ageDays * 86_400)], ofItemAtPath: url.path)
        return url
    }

    private func preview(in cache: URL, ageDays: Double) throws -> URL {
        try file(cache.appendingPathComponent(ExportScratchTests.previewName()), ageDays: ageDays)
    }

    private func chosen(_ url: URL) throws -> CacheSettings.Folder {
        try XCTUnwrap(CacheLocation.choose(url))
    }

    // MARK: Stored values

    func testNothingStoredIsTheRuleThatWasFixedBefore() {
        let settings = CacheSettings.load(from: defaults)
        XCTAssertEqual(settings.maxAgeDays, 14)
        XCTAssertEqual(settings.maxGigabytes, 15)
        XCTAssertNil(settings.folder)
        XCTAssertEqual(settings.policy, .mediaDefault)
    }

    func testChoicesComeBackFromTheSameDefaults() {
        let folder = CacheSettings.Folder(path: "/Volumes/Scratch/Caches", volumeUUID: nil, marker: "M")
        CacheSettings(maxAgeDays: nil, maxGigabytes: 50, folder: folder).save(to: defaults)
        let again = CacheSettings.load(from: defaults)
        XCTAssertNil(again.maxAgeDays, "never by age")
        XCTAssertEqual(again.maxGigabytes, 50)
        XCTAssertEqual(again.folder, folder)

        CacheSettings.setFolder(nil, in: defaults)
        XCTAssertNil(CacheSettings.load(from: defaults).folder)
        XCTAssertNil(defaults.object(forKey: CacheSettings.Key.folderMarker))
        XCTAssertEqual(CacheSettings.load(from: defaults).maxGigabytes, 50, "the limits are left alone")
    }

    func testARelativePathIsNoFolder() {
        defaults.set("Caches", forKey: CacheSettings.Key.folderPath)
        XCTAssertNil(CacheSettings.load(from: defaults).folder)
    }

    func testHugeStoredNumbersAreClampedNotTrapped() {
        defaults.set(Int.max, forKey: CacheSettings.Key.maxGigabytes)
        defaults.set(1e300, forKey: CacheSettings.Key.maxAgeDays)
        let settings = CacheSettings.load(from: defaults)
        XCTAssertEqual(settings.maxGigabytes, CacheSettings.maxGigabytesRange.upperBound)
        XCTAssertEqual(settings.maxAgeDays, CacheSettings.maxAgeDaysRange.upperBound)
        XCTAssertEqual(settings.policy.maxBytes, 1_000_000 * 1_000_000_000)

        defaults.set(-5, forKey: CacheSettings.Key.maxGigabytes)
        defaults.set(Double.nan, forKey: CacheSettings.Key.maxAgeDays)
        XCTAssertNil(CacheSettings.load(from: defaults).maxGigabytes)
        XCTAssertNil(CacheSettings.load(from: defaults).maxAgeDays)
    }

    func testTheChosenRetentionIsThePolicy() {
        let threeDays = CacheSettings(maxAgeDays: 3, maxGigabytes: nil)
        XCTAssertEqual(threeDays.policy.maxAge, 3 * 86_400)
        XCTAssertEqual(threeDays.policy.maxBytes, .max)
        XCTAssertEqual(CacheSettings(maxAgeDays: nil, maxGigabytes: 5).policy.maxAge, .infinity)
    }

    // MARK: The previews, and only they

    func testTheChosenRetentionReachesThePreviews() throws {
        let previews = try dir("Library/Caches/AlphaDCP/SourcePreview")
        let week = try preview(in: previews, ageDays: 5)
        let month = try preview(in: previews, ageDays: 100)

        ExportScratch.sweepPreviews(previewCaches: [previews], settings: CacheSettings(maxAgeDays: nil, maxGigabytes: nil),
                                    now: now)
        XCTAssertTrue(fm.fileExists(atPath: week.path), "never by age")
        XCTAssertTrue(fm.fileExists(atPath: month.path))

        ExportScratch.sweepPreviews(previewCaches: [previews], settings: CacheSettings(maxAgeDays: 3, maxGigabytes: nil),
                                    now: now)
        XCTAssertFalse(fm.fileExists(atPath: week.path))
        XCTAssertFalse(fm.fileExists(atPath: month.path))
    }

    /// The sister app may be playing sound it extracted an hour ago: no
    /// AlphaDCP setting reaches the shared folder. The launch sweep keeps
    /// AlphaShared's own rule there, whatever is chosen.
    func testTheSharedSoundFolderIgnoresEverySetting() throws {
        let previews = try dir("Library/Caches/AlphaDCP/SourcePreview")
        let media = try dir("DCPMedia")
        let temp = try dir("tmp")
        let hourOld = try file(media.appendingPathComponent("c1/audio-stereo-a.wav"), ageDays: 1.0 / 24)
        let fiveDays = try file(media.appendingPathComponent("c2/audio-stereo-b.wav"), ageDays: 5)
        let strictest = CacheSettings(maxAgeDays: 3, maxGigabytes: 5)

        ExportScratch.sweepPreviews(previewCaches: [previews], settings: strictest, now: now)
        ExportScratch.sweepCaches(temporary: temp, previewCaches: [previews], mediaCache: media,
                                  settings: strictest, now: now)
        XCTAssertTrue(fm.fileExists(atPath: hourOld.path))
        XCTAssertTrue(fm.fileExists(atPath: fiveDays.path), "the shared rule is two weeks")

        let old = try file(media.appendingPathComponent("c3/audio-stereo-c.wav"), ageDays: 30)
        ExportScratch.sweepCaches(temporary: temp, previewCaches: [previews], mediaCache: media,
                                  settings: CacheSettings(maxAgeDays: nil, maxGigabytes: nil), now: now)
        XCTAssertFalse(fm.fileExists(atPath: old.path), "and a looser choice does not keep it longer")
    }

    func testTheSizeLimitTrimsTheLeastRecentlyUsedPreview() throws {
        let previews = try dir("previews/AlphaDCP/SourcePreview")
        let older = try preview(in: previews, ageDays: 2)
        let newer = try preview(in: previews, ageDays: 1)
        var policy = CacheSettings(maxAgeDays: nil, maxGigabytes: 1).policy
        policy.maxBytes = 5_000   // one 4 KB file fits, two do not
        DCPSourcePreview.sweep(cache: previews, policy: policy, now: now)
        XCTAssertFalse(fm.fileExists(atPath: older.path))
        XCTAssertTrue(fm.fileExists(atPath: newer.path))
    }

    // MARK: Where the previews are

    /// A test that opens a composition with linked sound writes its preview
    /// where the app would. That must never be the account's real folder:
    /// the sweep that follows holds it to the default ceiling.
    func testUnderATestRunnerTheCachesAreTheRunsOwn() {
        let real = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].standardizedFileURL.path
        let temp = FileManager.default.temporaryDirectory.standardizedFileURL.path
        for folder in [CacheLocation.systemCaches, DCPSourcePreview.defaultCache, DCPSourcePreview.activeCache] {
            let path = folder.standardizedFileURL.path
            XCTAssertFalse(path.hasPrefix(real), "\(path) is under the real caches")
            XCTAssertTrue(path.hasPrefix(temp), "\(path) is not under the temporary folder")
        }
    }

    func testNoFolderChosenIsTheSystemCaches() throws {
        let system = try dir("Library/Caches")
        let resolved = CacheLocation.resolve(CacheSettings(), systemCaches: system)
        XCTAssertEqual(resolved.previewCache, system.appendingPathComponent("AlphaDCP/SourcePreview", isDirectory: true))
        XCTAssertFalse(resolved.isFallback)
        XCTAssertEqual(CacheLocation.previewCaches(CacheSettings(), systemCaches: system), [resolved.previewCache])
    }

    func testAChosenFolderGetsAnAppNamedSubfolder() throws {
        let system = try dir("Library/Caches")
        let scratch = try dir("Volumes/Scratch")
        let settings = CacheSettings(folder: try chosen(scratch))
        XCTAssertNotNil(settings.folder?.volumeUUID, "a local volume has an identity")
        let resolved = CacheLocation.resolve(settings, systemCaches: system)
        XCTAssertFalse(resolved.isFallback)
        XCTAssertEqual(resolved.previewCache.path, scratch.appendingPathComponent("AlphaDCP/SourcePreview").path)
        XCTAssertEqual(CacheLocation.previewCaches(settings, systemCaches: system).map(\.path),
                       [resolved.previewCache.path, CacheLocation.previewCache(under: system).path],
                       "the default location is still swept: it holds what was made before")
    }

    func testAFolderThatIsNotThereFallsBackAndIsNotCreated() throws {
        let system = try dir("Library/Caches")
        let gone = root.appendingPathComponent("Volumes/Shuttle", isDirectory: true)
        let settings = CacheSettings(folder: .init(path: gone.path, volumeUUID: "ABCD"))
        let resolved = CacheLocation.resolve(settings, systemCaches: system)
        XCTAssertTrue(resolved.isFallback)
        XCTAssertEqual(resolved.previewCache, CacheLocation.previewCache(under: system))
        XCTAssertEqual(CacheLocation.previewCaches(settings, systemCaches: system), [resolved.previewCache])
        XCTAssertFalse(fm.fileExists(atPath: gone.path), "never made on the system disk under the drive's name")
    }

    func testAFolderOnAnotherVolumeThanTheChosenOneFallsBack() throws {
        let system = try dir("Library/Caches")
        // What is left at a mount point when the drive is not there: a folder
        // of the same path, on the system disk.
        let mountPoint = try dir("Volumes/Scratch")
        let settings = CacheSettings(folder: .init(path: mountPoint.path, volumeUUID: "NOT-THIS-VOLUME"))
        XCTAssertTrue(CacheLocation.resolve(settings, systemCaches: system).isFallback)
    }

    /// A volume with no identity (some shares) is the chosen one only while
    /// the marker written when it was chosen is there with the same id.
    func testAVolumeWithoutIdentityNeedsItsMarker() throws {
        let system = try dir("Library/Caches")
        let share = try dir("Volumes/Share")
        XCTAssertTrue(CacheLocation.resolve(CacheSettings(folder: .init(path: share.path, volumeUUID: nil)),
                                            systemCaches: system).isFallback, "no identity, no marker: not used")

        let appFolder = try dir("Volumes/Share/AlphaDCP")
        try Data("ID-1".utf8).write(to: appFolder.appendingPathComponent(CacheLocation.markerName))
        let marked = CacheSettings(folder: .init(path: share.path, volumeUUID: nil, marker: "ID-1"))
        XCTAssertFalse(CacheLocation.resolve(marked, systemCaches: system).isFallback)

        let otherShare = CacheSettings(folder: .init(path: share.path, volumeUUID: nil, marker: "ID-2"))
        XCTAssertTrue(CacheLocation.resolve(otherShare, systemCaches: system).isFallback,
                      "another share mounted at the same path")
    }

    func testAReadOnlyFolderFallsBack() throws {
        let system = try dir("Library/Caches")
        let locked = try dir("Locked")
        let settings = CacheSettings(folder: try chosen(locked))
        try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: locked.path)
        XCTAssertTrue(CacheLocation.resolve(settings, systemCaches: system).isFallback)
    }

    // MARK: Links

    /// `<location>/AlphaDCP` or `…/SourcePreview` is a link: the location is
    /// not used, and nothing behind the link is touched by any sweep.
    func testALinkedAppFolderOrPreviewFolderIsNeverUsedNorSwept() throws {
        for linked in ["AlphaDCP", "AlphaDCP/SourcePreview"] {
            let system = try dir("Library/Caches-\(linked.count)")
            let scratch = try dir("Scratch-\(linked.count)")
            let victim = try dir("Victim-\(linked.count)")
            let victimPreviews = linked == "AlphaDCP"
                ? try dir("Victim-\(linked.count)/SourcePreview") : victim
            let theirs = try preview(in: victimPreviews, ageDays: 400)
            let theirScratch = try folder(victimPreviews.appendingPathComponent("prep-X"), ageDays: 400)
            let settings = CacheSettings(maxAgeDays: 3, maxGigabytes: 1, folder: try chosen(scratch))
            if linked == "AlphaDCP/SourcePreview" { _ = try dir("Scratch-\(linked.count)/AlphaDCP") }
            try fm.createSymbolicLink(at: scratch.appendingPathComponent(linked), withDestinationURL: victim)

            XCTAssertNil(CacheLocation.choose(scratch), linked)
            let resolved = CacheLocation.resolve(settings, systemCaches: system)
            XCTAssertTrue(resolved.isFallback, linked)
            XCTAssertEqual(CacheLocation.previewCaches(settings, systemCaches: system),
                           [CacheLocation.previewCache(under: system)], linked)

            // And whoever hands the linked path to a sweep anyway gets nothing done.
            let throughLink = CacheLocation.previewCache(under: scratch)
            DCPSourcePreview.sweep(cache: throughLink, policy: settings.policy, now: now)
            ExportScratch.sweepOrphans(temporary: try dir("tmp"), previewCaches: [throughLink],
                                       defaultPreviewCache: throughLink, defaults: defaults, now: now)
            ExportScratch.clearCaches(temporary: try dir("tmp"), previewCaches: [throughLink],
                                      mediaCache: try dir("media"), now: now)
            XCTAssertEqual(ExportScratch.clearPreviewCache(at: throughLink, now: now), 0, linked)
            XCTAssertTrue(fm.fileExists(atPath: theirs.path), linked)
            XCTAssertTrue(fm.fileExists(atPath: theirScratch.path), linked)
        }
    }

    // MARK: Foreign files

    func testForeignFilesSurviveEverySweepAndClear() throws {
        let system = try dir("Library/Caches")
        let scratch = try dir("Scratch")
        let settings = CacheSettings(maxAgeDays: 3, maxGigabytes: 1, folder: try chosen(scratch))
        let previews = CacheLocation.resolve(settings, systemCaches: system).previewCache
        let ours = try preview(in: previews, ageDays: 400)
        // Someone else's material, inside and beside the folders AlphaDCP made.
        let foreign = [
            try file(scratch.appendingPathComponent("their-render.mov"), ageDays: 400),
            try file(scratch.appendingPathComponent("AlphaDCP/notes.txt"), ageDays: 400),
            try file(previews.appendingPathComponent("their-render.mov"), ageDays: 400),
            try file(previews.appendingPathComponent("Project/old.wav"), ageDays: 400),
            try file(previews.appendingPathComponent("aaaa-1111.mxf"), ageDays: 400),
        ]
        let caches = CacheLocation.previewCaches(settings, systemCaches: system)
        let media = try dir("DCPMedia")
        let temp = try dir("tmp")

        ExportScratch.sweepOrphans(temporary: temp, previewCaches: caches,
                                   defaultPreviewCache: CacheLocation.previewCache(under: system),
                                   defaults: defaults, now: now)
        ExportScratch.sweepCaches(temporary: temp, previewCaches: caches, mediaCache: media,
                                  settings: settings, now: now)
        XCTAssertFalse(fm.fileExists(atPath: ours.path))
        try file(ours, ageDays: 400)
        ExportScratch.sweepPreviews(previewCaches: caches, settings: settings, now: now)
        try file(ours, ageDays: 400)
        ExportScratch.clearCaches(temporary: temp, previewCaches: caches, mediaCache: media, now: now)
        XCTAssertFalse(fm.fileExists(atPath: ours.path))
        try file(ours, ageDays: 400)
        ExportScratch.clearPreviewCache(at: previews, now: now)
        XCTAssertFalse(fm.fileExists(atPath: ours.path))
        for kept in foreign {
            XCTAssertTrue(fm.fileExists(atPath: kept.path), kept.path)
        }
        XCTAssertEqual(ExportScratch.previewSize(at: previews), 0, "foreign files are not counted as ours")
    }

    // MARK: Scratch on a shared volume

    func testScratchInAChosenLocationGoesOnlyOnceADayOld() throws {
        let system = try dir("Library/Caches")
        let scratch = try dir("Scratch")
        let settings = CacheSettings(folder: try chosen(scratch))
        let previews = CacheLocation.resolve(settings, systemCaches: system).previewCache
        let defaultPreviews = try dir("Library/Caches/AlphaDCP/SourcePreview")
        let otherMacs = try folder(previews.appendingPathComponent("prep-\(UUID().uuidString)"), ageDays: 0.01)
        let otherPartial = try file(previews.appendingPathComponent("\(UUID().uuidString).partial"), ageDays: 0.01)
        let abandoned = try folder(previews.appendingPathComponent("prep-\(UUID().uuidString)"), ageDays: 2)
        let ownFresh = try file(defaultPreviews.appendingPathComponent("x.partial"), ageDays: 0.01)

        ExportScratch.sweepOrphans(temporary: try dir("tmp"),
                                   previewCaches: CacheLocation.previewCaches(settings, systemCaches: system),
                                   defaultPreviewCache: defaultPreviews, defaults: defaults, now: now)
        XCTAssertTrue(fm.fileExists(atPath: otherMacs.path), "another Mac may be writing it")
        XCTAssertTrue(fm.fileExists(atPath: otherPartial.path))
        XCTAssertFalse(fm.fileExists(atPath: abandoned.path))
        XCTAssertFalse(fm.fileExists(atPath: ownFresh.path), "this account's own folder: as it always was")
    }

    // MARK: Clearing the old location

    func testClearingTheOldLocationRefusesAnyOtherFolder() throws {
        let scratch = try dir("Scratch")
        let theirs = try file(scratch.appendingPathComponent("their-render.mov"), ageDays: 400)
        XCTAssertEqual(ExportScratch.clearPreviewCache(at: scratch, now: now), 0)
        XCTAssertEqual(ExportScratch.clearPreviewCache(at: scratch.appendingPathComponent("AlphaDCP"), now: now), 0)
        XCTAssertTrue(fm.fileExists(atPath: theirs.path))
    }

    func testClearingTheOldLocationRemovesOnlyWhatAlphaDCPMade() throws {
        let scratch = try dir("Scratch")
        let theirs = try file(scratch.appendingPathComponent("their-render.mov"), ageDays: 400)
        let previews = CacheLocation.previewCache(under: scratch)
        _ = try preview(in: previews, ageDays: 1)
        try file(previews.appendingPathComponent("bbbb.partial"), ageDays: 2)
        try folder(previews.appendingPathComponent("prep-X"), ageDays: 2)

        XCTAssertGreaterThan(ExportScratch.clearPreviewCache(at: previews, now: now), 0)
        XCTAssertFalse(fm.fileExists(atPath: previews.path), "emptied, then removed")
        XCTAssertFalse(fm.fileExists(atPath: scratch.appendingPathComponent("AlphaDCP").path))
        XCTAssertTrue(fm.fileExists(atPath: scratch.path), "the chosen folder itself stays")
        XCTAssertTrue(fm.fileExists(atPath: theirs.path))
    }

    // MARK: Permissions

    /// On a volume with no identity a marker goes into `AlphaDCP`: an
    /// existing folder keeps its permissions, a new one is the owner's alone.
    func testChoosingAFolderLeavesAnExistingAppFolderAsItIs() throws {
        let shared = try dir("Shared")
        let appFolder = try dir("Shared/AlphaDCP")
        try fm.setAttributes([.posixPermissions: 0o775], ofItemAtPath: appFolder.path)
        let chosen = try XCTUnwrap(CacheLocation.choose(shared, volumeUUID: { _ in nil }))
        XCTAssertNotNil(chosen.marker)
        XCTAssertEqual((try fm.attributesOfItem(atPath: appFolder.path)[.posixPermissions] as? NSNumber)?.intValue,
                       0o775)

        let fresh = try dir("Fresh")
        XCTAssertNotNil(CacheLocation.choose(fresh, volumeUUID: { _ in nil }))
        let made = fresh.appendingPathComponent("AlphaDCP").path
        XCTAssertEqual((try fm.attributesOfItem(atPath: made)[.posixPermissions] as? NSNumber)?.intValue, 0o700)
    }

    // MARK: Known without waiting

    /// The sweeps take the monitor's answer, default folder first: knowing
    /// where to sweep never touches a chosen folder's disk.
    func testTheFoldersToSweepComeFromTheMonitorDefaultFirst() {
        let fallback = root.appendingPathComponent("Library/Caches/AlphaDCP/SourcePreview", isDirectory: true)
        // A path on a share that is not there: nothing may stat it.
        let away = URL(fileURLWithPath: "/Volumes/\(UUID().uuidString)/AlphaDCP/SourcePreview", isDirectory: true)
        XCTAssertEqual(DCPSourcePreview.knownCaches(active: away, default: fallback), [fallback, away])
        XCTAssertEqual(DCPSourcePreview.knownCaches(active: fallback, default: fallback), [fallback])
    }

    /// Settings measuring the caches on every visit while a share hangs:
    /// one measure runs, the others wait for its answer.
    func testAMeasureAskedForAgainWhileItRunsIsNotStartedTwice() {
        let flight = SingleFlight<Int>(label: "test")
        let gate = DispatchSemaphore(value: 0)
        let counter = Counter()
        let both = expectation(description: "both answered")
        both.expectedFulfillmentCount = 2
        for _ in 0..<2 {
            flight.run({ counter.increment(); gate.wait(); return 7 }) { value in
                XCTAssertEqual(value, 7)
                both.fulfill()
            }
        }
        gate.signal()
        wait(for: [both], timeout: 5)
        XCTAssertEqual(counter.value, 1)
    }

    /// At launch a chosen location is swept on its own: its scratch a day
    /// old, its previews to the settings — and nothing in the default one.
    func testAChosenLocationIsSweptOnItsOwn() throws {
        let previews = try dir("Scratch/AlphaDCP/SourcePreview")
        let old = try preview(in: previews, ageDays: 30)
        let fresh = try folder(previews.appendingPathComponent("prep-\(UUID().uuidString)"), ageDays: 0.01)
        let stale = try folder(previews.appendingPathComponent("prep-\(UUID().uuidString)"), ageDays: 2)
        ExportScratch.sweepChosenLocation(previews, settings: CacheSettings(maxAgeDays: 14), now: now)
        XCTAssertFalse(fm.fileExists(atPath: old.path))
        XCTAssertTrue(fm.fileExists(atPath: fresh.path))
        XCTAssertFalse(fm.fileExists(atPath: stale.path))
    }

    func testTheMonitorAnswersAtOnceAndNeverWithAStaleChoice() throws {
        let system = try dir("Library/Caches")
        let scratch = try dir("Scratch")
        let choice = try chosen(scratch)
        let box = SettingsBox()
        let monitor = CacheLocationMonitor(settings: { box.value }, systemCaches: system, staleAfter: 3_600)
        XCTAssertEqual(monitor.current.previewCache, CacheLocation.previewCache(under: system),
                       "the default until a resolution has come back")

        let first = expectation(description: "first")
        monitor.refresh { _ in first.fulfill() }
        box.value = CacheSettings(folder: choice)     // changed while the first may still run
        let second = expectation(description: "second")
        var answer: CacheLocation.Resolved?
        monitor.refresh { answer = $0; second.fulfill() }
        wait(for: [first, second], timeout: 5)
        XCTAssertEqual(answer?.previewCache.path, CacheLocation.previewCache(under: scratch).path)
        XCTAssertEqual(monitor.current.previewCache.path, CacheLocation.previewCache(under: scratch).path)
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.lock(); count += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}

private final class SettingsBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = CacheSettings()
    var value: CacheSettings {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}
