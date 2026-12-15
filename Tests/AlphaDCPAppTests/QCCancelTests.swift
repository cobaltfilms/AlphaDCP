import XCTest
import AlphaSubDCPRead
@testable import AlphaDCPApp

/// A QC stopped, refused or failed leaves nothing saying it still runs: not
/// the session, not the queue row of the export it followed (#40). The
/// external checker is a stub that runs until it is cancelled.
@MainActor
final class QCCancelTests: XCTestCase {

    /// Stands in for ClairMeta: runs until cancelled, counting its starts
    /// and the terminations its cancel sent.
    final class StubChecker: @unchecked Sendable {
        private let lock = NSLock()
        private var _started = 0
        private var _terminated = 0
        var started: Int { lock.lock(); defer { lock.unlock() }; return _started }
        var terminated: Int { lock.lock(); defer { lock.unlock() }; return _terminated }
        /// What it ends with when not cancelled: a report or an error.
        var outcome: Result<DCPValidator.Report, Error>?

        var runner: DCPQCSession.Runner {
            { [self] packageURL, _, _, _ in
                lock.lock(); _started += 1; lock.unlock()
                if let outcome { return try outcome.get() }
                return try await withTaskCancellationHandler {
                    try await Task.sleep(nanoseconds: 60_000_000_000)
                    return DCPValidator.Report(packageName: packageURL.lastPathComponent)
                } onCancel: { [self] in
                    lock.lock(); _terminated += 1; lock.unlock()
                }
            }
        }
    }

    private var folder: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("QCCancelTests-\(UUID().uuidString)")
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

    /// A queue holding one finished export of `packageURL`.
    private func queue(exporting packageURL: URL) async -> DCPJobQueue {
        let queue = DCPJobQueue()
        queue.enqueueDCP(title: "Export", detail: "", outputURL: packageURL) { _ in [packageURL] }
        let done = await waitUntil { queue.jobs.first?.state == .finished }
        XCTAssertTrue(done)
        return queue
    }

    private func session(_ stub: StubChecker) -> DCPQCSession {
        let session = DCPQCSession()
        session.runner = stub.runner
        return session
    }

    func testCancellingTheQCAfterAnExportMarksItsRowCancelled() async throws {
        let package = try package("Export_FTR")
        let queue = await queue(exporting: package)
        let stub = StubChecker()
        let session = session(stub)

        XCTAssertTrue(session.startAfterExport(packageURL: package, deep: false, sessionKeys: [:],
                                               record: { queue.setQC($0, forPackageAt: package) }))
        XCTAssertEqual(queue.jobs.first?.qc, .running)
        let started = await waitUntil { stub.started == 1 }
        XCTAssertTrue(started)

        session.cancel()
        let stopped = await waitUntil { session.phase == .cancelled }
        XCTAssertTrue(stopped)
        XCTAssertEqual(stub.terminated, 1, "the checker was told to stop")
        XCTAssertEqual(queue.jobs.first?.qc, .cancelled, "the row no longer says it is validating")
        XCTAssertFalse(session.isRunning)
        XCTAssertNil(session.report)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: DCPQCSession.reportURL(besidePackageAt: package).path), "no report for a cancelled run")

        // A new check starts at once.
        let other = try self.package("Other_FTR")
        XCTAssertTrue(session.start(packageURL: other, deep: false))
        XCTAssertTrue(session.isRunning)
        session.cancel()
        _ = await waitUntil { session.phase == .cancelled }
    }

    func testASecondCheckWhileOneRunsIsRefusedAndLeavesItsRowAlone() async throws {
        let first = try package("First_FTR")
        let second = try package("Second_FTR")
        let queue = await queue(exporting: second)
        let stub = StubChecker()
        let session = session(stub)

        XCTAssertTrue(session.start(packageURL: first, deep: false))
        var recorded: [DCPJobQueue.Job.QC] = []
        XCTAssertFalse(session.startAfterExport(packageURL: second, deep: false, sessionKeys: [:],
                                                record: { recorded.append($0); queue.setQC($0, forPackageAt: second) }))
        XCTAssertTrue(recorded.isEmpty)
        XCTAssertNil(queue.jobs.first?.qc, "a check that never started says nothing on the row")
        XCTAssertEqual(session.packageURL, first, "the running check is untouched")
        let started = await waitUntil { stub.started == 1 }
        XCTAssertTrue(started)

        session.cancel()
        XCTAssertEqual(session.phase, .cancelled)
        XCTAssertEqual(stub.started, 1, "the refused check never ran")
    }

    func testACheckerThatCannotStartIsAToolFailureNotACancel() async throws {
        let package = try package("Broken_FTR")
        let queue = await queue(exporting: package)
        let stub = StubChecker()
        stub.outcome = .failure(CocoaError(.executableNotLoadable))
        let session = session(stub)

        session.startAfterExport(packageURL: package, deep: true, sessionKeys: [:],
                                 record: { queue.setQC($0, forPackageAt: package) })
        let ended = await waitUntil { session.phase == .finished }
        XCTAssertTrue(ended)
        guard case .toolFailed = queue.jobs.first?.qc else {
            return XCTFail("expected a tool failure on the row, got \(String(describing: queue.jobs.first?.qc))")
        }
        XCTAssertEqual(session.report?.toolFailed, true)
        XCTAssertNil(session.savedReportURL, "a check that did not run writes no verdict beside the package")
        XCTAssertFalse(session.isRunning)
    }

    func testAToolErrorReportIsAToolFailureOnTheRow() async throws {
        let package = try package("Missing_FTR")
        let queue = await queue(exporting: package)
        let stub = StubChecker()
        stub.outcome = .success(DCPValidator.Report(packageName: package.lastPathComponent,
                                                    toolError: "ClairMeta is not installed", toolFailed: true))
        let session = session(stub)

        session.startAfterExport(packageURL: package, deep: false, sessionKeys: [:],
                                 record: { queue.setQC($0, forPackageAt: package) })
        let ended = await waitUntil { session.phase == .finished }
        XCTAssertTrue(ended)
        XCTAssertEqual(queue.jobs.first?.qc, .toolFailed("ClairMeta is not installed"))
    }

    /// A checker that ignores the cancel until it is let go: a tool of its
    /// own still holding the output open.
    final class StuckChecker: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, Never>?
        private var _started = false
        var started: Bool { lock.lock(); defer { lock.unlock() }; return _started }

        var runner: DCPQCSession.Runner {
            { [self] packageURL, _, _, _ in
                await withCheckedContinuation { continuation in
                    lock.lock(); self.continuation = continuation; _started = true; lock.unlock()
                }
                return DCPValidator.Report(packageName: packageURL.lastPathComponent)
            }
        }

        func letGo() {
            lock.lock(); let continuation = self.continuation; self.continuation = nil; lock.unlock()
            continuation?.resume()
        }
    }

    func testACancelFreesTheSessionWithoutWaitingForTheCheckerToWindDown() async throws {
        let package = try package("Stuck_FTR")
        let queue = await queue(exporting: package)
        let stuck = StuckChecker()
        let session = DCPQCSession()
        session.runner = stuck.runner

        session.startAfterExport(packageURL: package, deep: false, sessionKeys: [:],
                                 record: { queue.setQC($0, forPackageAt: package) })
        let started = await waitUntil { stuck.started }
        XCTAssertTrue(started)

        session.cancel()
        XCTAssertEqual(session.phase, .cancelled, "at once, not when the checker's output closes")
        XCTAssertEqual(queue.jobs.first?.qc, .cancelled)

        // A new check starts at once, and the old run's late ending leaves it alone.
        let next = try self.package("Next_FTR")
        let stub = StubChecker()
        session.runner = stub.runner
        XCTAssertTrue(session.start(packageURL: next, deep: false))
        stuck.letGo()
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(session.phase, .running)
        XCTAssertEqual(session.packageURL, next)
        XCTAssertNil(session.report)
        XCTAssertEqual(queue.jobs.first?.qc, .cancelled, "the old row is not overwritten")

        session.cancel()
        XCTAssertEqual(session.phase, .cancelled)
    }

    /// The queue row says what the table says: checks, not messages.
    func testTheRowCountsChecksAsTheTableDoes() async throws {
        let package = try package("Counted_FTR")
        let queue = await queue(exporting: package)
        let stub = StubChecker()
        let failing = DCPValidator.CheckResult(
            name: "Hash of every asset matches the packing list", identifier: "check_assets_pkl_hash",
            category: .packingList, messages: (1...5).map { .init(level: .error, text: "Hash mismatch for reel\($0).mxf") })
        stub.outcome = .success(DCPValidator.Report(packageName: package.lastPathComponent, checks: [failing]))
        let session = session(stub)

        session.startAfterExport(packageURL: package, deep: false, sessionKeys: [:],
                                 record: { queue.setQC($0, forPackageAt: package) })
        let ended = await waitUntil { session.phase == .finished }
        XCTAssertTrue(ended)
        XCTAssertEqual(queue.jobs.first?.qc, .done(valid: false, summary: "QC found 1 error."))
    }
}
