import XCTest
import AlphaSubDCPRead
@testable import AlphaDCPApp

/// The check after an export waits for a check already running instead of
/// being dropped: a feature's check takes minutes, and a package exported
/// behind it used to be left with no report. And a result is
/// shown for the project it is about, not for whichever is open.
@MainActor
final class QCWaitingLineTests: XCTestCase {

    /// Stands in for ClairMeta: a run ends when its package is released, or
    /// when it is cancelled.
    final class GatedChecker: @unchecked Sendable {
        private let lock = NSLock()
        private var _started: [String] = []
        private var released: Set<String> = []
        /// Packages whose check cannot run at all (the tool is missing).
        var failing: Set<String> = []
        var started: [String] { lock.lock(); defer { lock.unlock() }; return _started }

        func release(_ packageURL: URL) {
            lock.lock(); released.insert(packageURL.lastPathComponent); lock.unlock()
        }

        var runner: DCPQCSession.Runner {
            { [self] packageURL, _, _, _ in
                let name = packageURL.lastPathComponent
                lock.lock(); _started.append(name); lock.unlock()
                while true {
                    try Task.checkCancellation()
                    lock.lock(); let go = released.contains(name); lock.unlock()
                    if go, failing.contains(name) { throw CocoaError(.fileNoSuchFile) }
                    if go { return DCPValidator.Report(packageName: name) }
                    try await Task.sleep(nanoseconds: 5_000_000)
                }
            }
        }
    }

    private var folder: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("QCWaitingLineTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func package(_ name: String) throws -> URL {
        let url = folder.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func waitUntil(_ condition: @escaping @MainActor () -> Bool, timeout: TimeInterval = 10) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return condition()
    }

    private func session(_ checker: GatedChecker) -> DCPQCSession {
        let session = DCPQCSession()
        session.runner = checker.runner
        return session
    }

    private func isDone(_ qc: DCPJobQueue.Job.QC?) -> Bool {
        if case .done = qc { return true }
        return false
    }

    // MARK: The waiting line

    func testTheCheckAfterAnExportWaitsForTheOneRunningThenRuns() async throws {
        let feature = try package("Feature_FTR")
        let short = try package("Short_SHR")
        let checker = GatedChecker()
        let session = session(checker)

        var featureRow: [DCPJobQueue.Job.QC] = []
        XCTAssertTrue(session.startAfterExport(packageURL: feature, deep: false, sessionKeys: [:],
                                               record: { featureRow.append($0) }))
        var recorded: [DCPJobQueue.Job.QC] = []
        XCTAssertFalse(session.startAfterExport(packageURL: short, deep: false, sessionKeys: [:],
                                                record: { recorded.append($0) }),
                       "it did not start: it waits")
        XCTAssertEqual(recorded, [.waiting])
        XCTAssertEqual(session.waitingPackages, [short])
        XCTAssertEqual(session.packageURL, feature, "the running check is untouched")
        let first = await waitUntil { checker.started == ["Feature_FTR"] }
        XCTAssertTrue(first)

        checker.release(feature)
        let second = await waitUntil { checker.started == ["Feature_FTR", "Short_SHR"] }
        XCTAssertTrue(second, "the waiting check starts when the first ends")
        XCTAssertEqual(session.packageURL, short)
        XCTAssertEqual(session.waitingPackages, [])
        XCTAssertEqual(recorded, [.waiting, .running])
        // What the first check found is not lost with the screen: its row
        // has the verdict and its report is beside the package.
        XCTAssertTrue(isDone(featureRow.last))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: DCPQCSession.reportURL(besidePackageAt: feature).path), "the first check's report is written")

        checker.release(short)
        let done = await waitUntil { self.isDone(recorded.last) }
        XCTAssertTrue(done)
        XCTAssertEqual(session.phase, .finished)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: DCPQCSession.reportURL(besidePackageAt: short).path), "and so is the second's")
    }

    // MARK: A result that is nowhere else stays on show

    /// A check started by hand has no queue row: the screen is where its
    /// verdict is read. A check waiting behind it does not take its place
    /// until the operator says so.
    func testTheResultOfACheckStartedByHandStaysUntilTheOperatorMovesOn() async throws {
        let delivery = try package("Delivery_FTR")
        let short = try package("Short_SHR")
        let checker = GatedChecker()
        let session = session(checker)

        XCTAssertTrue(session.start(packageURL: delivery, deep: false))
        var row: [DCPJobQueue.Job.QC] = []
        session.startAfterExport(packageURL: short, deep: false, sessionKeys: [:], record: { row.append($0) })
        checker.release(delivery)
        checker.release(short)
        let finished = await waitUntil { session.phase == .finished }
        XCTAssertTrue(finished)
        try? await Task.sleep(nanoseconds: 150_000_000)

        XCTAssertEqual(session.packageURL, delivery, "the verdict asked for is still the one on show")
        XCTAssertNotNil(session.report)
        XCTAssertEqual(session.waitingPackages, [short])
        XCTAssertEqual(row, [.waiting])
        XCTAssertEqual(checker.started, ["Delivery_FTR"])

        session.checkNextWaiting()
        XCTAssertEqual(row, [.waiting, .running])
        XCTAssertEqual(session.packageURL, short)
        let done = await waitUntil { self.isDone(row.last) }
        XCTAssertTrue(done)
    }

    /// The report could not be written beside the package: the window holds
    /// the only copy, and "Save Report…" is how it is kept.
    func testAReportThatCouldNotBeSavedStaysOnShow() async throws {
        let locked = folder.appendingPathComponent("locked", isDirectory: true)
        let first = locked.appendingPathComponent("First_FTR", isDirectory: true)
        try FileManager.default.createDirectory(at: first, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked.path)
        addTeardownBlock {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
        }
        let second = try package("Second_FTR")
        let checker = GatedChecker()
        let session = session(checker)
        var rows: [[DCPJobQueue.Job.QC]] = [[], []]

        session.startAfterExport(packageURL: first, deep: false, sessionKeys: [:], record: { rows[0].append($0) })
        session.startAfterExport(packageURL: second, deep: false, sessionKeys: [:], record: { rows[1].append($0) })
        checker.release(first)
        checker.release(second)
        let finished = await waitUntil { session.phase == .finished }
        XCTAssertTrue(finished)
        try? await Task.sleep(nanoseconds: 150_000_000)

        XCTAssertNil(session.savedReportURL)
        XCTAssertNotNil(session.saveError)
        XCTAssertEqual(session.packageURL, first)
        XCTAssertNotNil(session.report, "the only copy of the report")
        XCTAssertEqual(rows[1], [.waiting])

        session.checkNextWaiting()
        let done = await waitUntil { self.isDone(rows[1].last) }
        XCTAssertTrue(done)
    }

    /// A check that could not run writes no report at all.
    func testACheckThatCouldNotRunStaysOnShow() async throws {
        let first = try package("First_FTR")
        let second = try package("Second_FTR")
        let checker = GatedChecker()
        checker.failing = ["First_FTR"]
        let session = session(checker)
        var rows: [[DCPJobQueue.Job.QC]] = [[], []]

        session.startAfterExport(packageURL: first, deep: false, sessionKeys: [:], record: { rows[0].append($0) })
        session.startAfterExport(packageURL: second, deep: false, sessionKeys: [:], record: { rows[1].append($0) })
        checker.release(first)
        let finished = await waitUntil { session.phase == .finished }
        XCTAssertTrue(finished)
        try? await Task.sleep(nanoseconds: 150_000_000)

        XCTAssertNotNil(session.report?.toolError)
        XCTAssertEqual(session.packageURL, first)
        XCTAssertEqual(rows[1], [.waiting])
        XCTAssertEqual(checker.started, ["First_FTR"])
    }

    // MARK: A waiting check whose package is no longer what it was

    /// The package was deleted and is being exported again under the same
    /// name: that export asks for its own check, and this one would read
    /// half a package.
    func testAWaitingCheckOfAPackageBeingWrittenAgainIsDropped() async throws {
        let packages = try ["A_FTR", "B_FTR", "C_FTR"].map(package)
        let checker = GatedChecker()
        let session = session(checker)
        var rows: [[DCPJobQueue.Job.QC]] = [[], [], []]

        session.startAfterExport(packageURL: packages[0], deep: false, sessionKeys: [:],
                                 record: { rows[0].append($0) })
        session.startAfterExport(packageURL: packages[1], deep: false, sessionKeys: [:],
                                 isStale: { true }, record: { rows[1].append($0) })
        session.startAfterExport(packageURL: packages[2], deep: false, sessionKeys: [:],
                                 record: { rows[2].append($0) })
        for url in packages { checker.release(url) }
        let done = await waitUntil { self.isDone(rows[2].last) }
        XCTAssertTrue(done)
        XCTAssertEqual(checker.started, ["A_FTR", "C_FTR"])
        XCTAssertEqual(rows[1], [.waiting], "nothing is said on the row of the job writing it again")
    }

    func testAWaitingCheckOfAPackageThatIsGoneIsCancelled() async throws {
        let first = try package("First_FTR")
        let gone = try package("Gone_FTR")
        let checker = GatedChecker()
        let session = session(checker)
        var rows: [[DCPJobQueue.Job.QC]] = [[], []]

        session.startAfterExport(packageURL: first, deep: false, sessionKeys: [:], record: { rows[0].append($0) })
        session.startAfterExport(packageURL: gone, deep: false, sessionKeys: [:], record: { rows[1].append($0) })
        try FileManager.default.removeItem(at: gone)
        checker.release(first)
        let done = await waitUntil { rows[1].last == .cancelled }
        XCTAssertTrue(done)
        XCTAssertEqual(rows[1], [.waiting, .cancelled])
        XCTAssertEqual(checker.started, ["First_FTR"])
        XCTAssertEqual(session.packageURL, first)
        XCTAssertEqual(session.phase, .finished)
    }

    func testSeveralExportsBehindOneCheckAreCheckedInTheirOrder() async throws {
        let packages = try ["A_FTR", "B_FTR", "C_FTR"].map(package)
        let checker = GatedChecker()
        let session = session(checker)
        var rows: [[DCPJobQueue.Job.QC]] = [[], [], []]

        for (index, url) in packages.enumerated() {
            session.startAfterExport(packageURL: url, deep: false, sessionKeys: [:],
                                     record: { rows[index].append($0) })
        }
        XCTAssertEqual(rows.map(\.first), [.running, .waiting, .waiting])
        XCTAssertEqual(session.waitingPackages, Array(packages.dropFirst()))

        for url in packages { checker.release(url) }
        let done = await waitUntil { rows.allSatisfy { self.isDone($0.last) } }
        XCTAssertTrue(done)
        XCTAssertEqual(checker.started, ["A_FTR", "B_FTR", "C_FTR"])
        XCTAssertEqual(rows[1].prefix(2), [.waiting, .running])
        XCTAssertEqual(session.waitingPackages, [])
    }

    func testCancellingTheRunningCheckStartsTheOneWaiting() async throws {
        let feature = try package("Feature_FTR")
        let short = try package("Short_SHR")
        let checker = GatedChecker()
        let session = session(checker)
        var first: [DCPJobQueue.Job.QC] = []
        var second: [DCPJobQueue.Job.QC] = []

        session.startAfterExport(packageURL: feature, deep: false, sessionKeys: [:], record: { first.append($0) })
        session.startAfterExport(packageURL: short, deep: false, sessionKeys: [:], record: { second.append($0) })
        session.cancel()

        XCTAssertEqual(first, [.running, .cancelled])
        XCTAssertEqual(second, [.waiting, .running], "the cancel was for the check that was running")
        XCTAssertTrue(session.isRunning)
        XCTAssertEqual(session.packageURL, short)
        session.cancel()
        XCTAssertEqual(second.last, .cancelled)
        XCTAssertFalse(session.isRunning)
    }

    func testQuittingDropsTheChecksStillWaiting() async throws {
        let feature = try package("Feature_FTR")
        let short = try package("Short_SHR")
        let checker = GatedChecker()
        let session = session(checker)
        var first: [DCPJobQueue.Job.QC] = []
        var second: [DCPJobQueue.Job.QC] = []

        session.startAfterExport(packageURL: feature, deep: false, sessionKeys: [:], record: { first.append($0) })
        session.startAfterExport(packageURL: short, deep: false, sessionKeys: [:], record: { second.append($0) })
        let started = await waitUntil { checker.started == ["Feature_FTR"] }
        XCTAssertTrue(started)

        session.cancelAll()
        XCTAssertEqual(first.last, .cancelled)
        XCTAssertEqual(second, [.waiting, .cancelled])
        XCTAssertFalse(session.isRunning)
        XCTAssertEqual(session.waitingPackages, [])
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(checker.started, ["Feature_FTR"], "nothing is started on the way out")
    }

    // MARK: A result is about its project

    /// Start the check after an export of `package` for `project`, and wait
    /// for its result.
    private func finishedCheck(of package: URL, for project: UUID?, in session: DCPQCSession,
                               _ checker: GatedChecker) async {
        checker.release(package)
        session.startAfterExport(packageURL: package, deep: false, sessionKeys: [:],
                                 projectID: project, record: { _ in })
        let finished = await waitUntil { session.phase == .finished }
        XCTAssertTrue(finished)
    }

    /// Seen 2026-12-30: with another project opened in the same copy, the
    /// export window still showed the previous project's verdict.
    func testTheResultOfAnotherProjectsExportGoesWhenAProjectIsOpened() async throws {
        let exported = try package("Export_FTR")
        let mine = UUID(), other = UUID()
        let checker = GatedChecker()
        let session = session(checker)
        await finishedCheck(of: exported, for: mine, in: session, checker)

        // The same project opened again (Open Recent, to drop its edits).
        session.projectChanged(openProject: mine)
        XCTAssertEqual(session.phase, .finished)
        XCTAssertNotNil(session.report)

        session.projectChanged(openProject: other)
        XCTAssertEqual(session.phase, .idle)
        XCTAssertNil(session.report)
        XCTAssertNil(session.packageURL)
    }

    /// The Quality Control window checks any DCP, opened as a project or
    /// not: that result is about the package it names and stays.
    func testTheResultOfAPackageChosenByHandStaysWhateverIsOpened() async throws {
        let delivery = try package("Delivery_FTR")
        let checker = GatedChecker()
        let session = session(checker)
        checker.release(delivery)
        session.start(packageURL: delivery, deep: false)
        let finished = await waitUntil { session.phase == .finished }
        XCTAssertTrue(finished)

        session.projectChanged(openProject: UUID())
        session.projectChanged(openProject: nil)
        XCTAssertEqual(session.phase, .finished)
        XCTAssertEqual(session.packageURL, delivery)
        XCTAssertNotNil(session.report)
    }

    /// "Validate" on the open project's imported package is that project's.
    func testTheCheckOfAProjectsImportedPackageIsThatProjects() async throws {
        let imported = try package("Imported_FTR")
        let mine = UUID()
        let checker = GatedChecker()
        let session = session(checker)
        checker.release(imported)
        session.start(packageURL: imported, deep: false, owner: mine)
        let finished = await waitUntil { session.phase == .finished }
        XCTAssertTrue(finished)

        session.projectChanged(openProject: mine)
        XCTAssertEqual(session.phase, .finished)
        session.projectChanged(openProject: UUID())
        XCTAssertEqual(session.phase, .idle)
    }

    /// A report that could not be saved is not thrown away by opening a
    /// project.
    func testAReportThatCouldNotBeSavedSurvivesAnotherProject() async throws {
        let locked = folder.appendingPathComponent("locked", isDirectory: true)
        let exported = locked.appendingPathComponent("Export_FTR", isDirectory: true)
        try FileManager.default.createDirectory(at: exported, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked.path)
        addTeardownBlock {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
        }
        let checker = GatedChecker()
        let session = session(checker)
        await finishedCheck(of: exported, for: UUID(), in: session, checker)
        XCTAssertNil(session.savedReportURL)

        session.projectChanged(openProject: UUID())
        XCTAssertEqual(session.phase, .finished)
        XCTAssertNotNil(session.report)
    }

    func testACheckInProgressGoesOnWhenAnotherProjectIsOpened() async throws {
        let exported = try package("Export_FTR")
        let checker = GatedChecker()
        let session = session(checker)
        session.startAfterExport(packageURL: exported, deep: false, sessionKeys: [:],
                                 projectID: UUID(), record: { _ in })

        session.projectChanged(openProject: UUID())
        XCTAssertTrue(session.isRunning)
        XCTAssertEqual(session.packageURL, exported)
        session.cancel()
    }

    /// The status bar's lights: the open project's packages only.
    func testAPackageAnotherProjectWroteIsNotTheOpenProjects() throws {
        let mine = UUID(), other = UUID()
        var a = DCPJobQueue.Job(title: "A", detail: "", outputURL: try package("A_FTR"))
        a.projectID = mine
        var b = DCPJobQueue.Job(title: "B", detail: "", outputURL: try package("B_FTR"))
        b.projectID = other
        let unknown = DCPJobQueue.Job(title: "C", detail: "", outputURL: try package("C_FTR"))
        let imported = try package("Imported_FTR")

        let shown = DCPQCMatrixView.packages(imported: imported, jobs: [a, b, unknown], openProject: mine)
        XCTAssertEqual(shown, Set([imported, a.outputURL, unknown.outputURL].map { $0.standardizedFileURL.path }))
        XCTAssertFalse(shown.contains(b.outputURL.standardizedFileURL.path))
    }
}
