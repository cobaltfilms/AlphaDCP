import XCTest
@testable import AlphaDCPApp

/// The authoring job queue: serial execution, failure semantics, cancellation
/// and progress coalescing. All queue interaction is @MainActor, matching the
/// queue itself.
@MainActor
final class DCPJobQueueTests: XCTestCase {

    private struct JobError: LocalizedError {
        var errorDescription: String? { "write failed" }
    }

    /// Lock-protected event log, safe to touch from the writer's @Sendable
    /// closure running off the main actor.
    private final class EventLog: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [String] = []
        func log(_ event: String) {
            lock.lock(); events.append(event); lock.unlock()
        }
        func snapshot() -> [String] {
            lock.lock(); defer { lock.unlock() }; return events
        }
    }

    /// Box for values the @MainActor onFinish closure hands back to the test.
    private final class Box: @unchecked Sendable {
        var called = false
        var urls: [URL] = []
    }

    private func url(_ name: String) -> URL { URL(fileURLWithPath: "/tmp/\(name)") }

    /// Poll on the main actor until `condition` holds or the deadline passes.
    private func waitUntil(_ condition: @escaping @MainActor () -> Bool,
                           timeout: TimeInterval = 10) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return condition()
    }

    // MARK: Serial execution

    /// Two packages written into the same directory at once is a half-written
    /// ASSETMAP — job B must not start before job A has fully finished.
    func testJobsRunSerially() async {
        let queue = DCPJobQueue()
        let log = EventLog()

        queue.enqueueDCP(title: "A", detail: "", outputURL: url("a")) { _ in
            log.log("A-start")
            Thread.sleep(forTimeInterval: 0.2)
            log.log("A-end")
            return [URL(fileURLWithPath: "/tmp/a")]
        }
        queue.enqueueDCP(title: "B", detail: "", outputURL: url("b")) { _ in
            log.log("B-start")
            log.log("B-end")
            return [URL(fileURLWithPath: "/tmp/b")]
        }

        let done = await waitUntil {
            queue.jobs.count == 2 && queue.jobs.allSatisfy { $0.state == .finished }
        }
        XCTAssertTrue(done, "both jobs should finish")
        XCTAssertEqual(log.snapshot(), ["A-start", "A-end", "B-start", "B-end"],
                       "B must not overlap A")
        XCTAssertEqual(queue.activeCount, 0)
    }

    // MARK: Failure semantics

    /// A failed write must NOT run its completion: onFinish is where QC and
    /// reveal hang off, and a failed job points them at a directory that is
    /// missing or half-written.
    func testFailedJobDoesNotRunOnFinish() async {
        let queue = DCPJobQueue()
        let box = Box()

        queue.enqueueDCP(title: "Bad", detail: "", outputURL: url("bad"),
                         write: { _ in throw JobError() },
                         onFinish: { urls in box.called = true; box.urls = urls })

        let done = await waitUntil { queue.jobs.first?.state == .failed("write failed") }
        XCTAssertTrue(done, "job should reach the failed state")
        // Let any (wrongly) scheduled onFinish run before asserting.
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertFalse(box.called, "onFinish must not run for a failed job")
        XCTAssertEqual(queue.activeCount, 0)
    }

    /// A failure must not wedge the queue: the next job still runs.
    func testFailedJobDoesNotBlockNextJob() async {
        let queue = DCPJobQueue()
        let log = EventLog()

        queue.enqueueDCP(title: "Bad", detail: "", outputURL: url("bad")) { _ in
            throw JobError()
        }
        queue.enqueueDCP(title: "Good", detail: "", outputURL: url("good")) { _ in
            log.log("Good-ran")
            return [URL(fileURLWithPath: "/tmp/good")]
        }

        let done = await waitUntil { queue.jobs.count == 2 && queue.jobs[1].state == .finished }
        XCTAssertTrue(done, "the queued job behind a failure must still run")
        XCTAssertEqual(log.snapshot(), ["Good-ran"])
    }

    // MARK: Success semantics

    /// A successful job runs onFinish on the main actor with the produced
    /// package URLs, and reports a full fraction.
    func testSuccessfulJobRunsOnFinishWithProducedURLs() async {
        let queue = DCPJobQueue()
        let box = Box()
        let produced = url("Package.dcp")

        queue.enqueueDCP(title: "OK", detail: "", outputURL: url("ok"),
                         write: { _ in [produced] },
                         onFinish: { urls in box.called = true; box.urls = urls })

        let done = await waitUntil { queue.jobs.first?.state == .finished }
        XCTAssertTrue(done)
        let settled = await waitUntil { box.called }
        XCTAssertTrue(settled, "onFinish must run for a successful job")
        XCTAssertEqual(box.urls, [produced])
        XCTAssertEqual(queue.jobs.first?.fraction, 1)
    }

    // MARK: Cancellation

    /// Cancelling a job that has not started marks it cancelled immediately
    /// and its write never runs.
    func testCancelBeforeStartMarksCancelledAndSkipsWork() async {
        let queue = DCPJobQueue()
        let log = EventLog()

        queue.enqueueDCP(title: "Slow", detail: "", outputURL: url("slow")) { _ in
            Thread.sleep(forTimeInterval: 0.25)
            log.log("Slow-ran")
            return [URL(fileURLWithPath: "/tmp/slow")]
        }
        queue.enqueueDCP(title: "Cancelled", detail: "", outputURL: url("cancelled")) { _ in
            log.log("Cancelled-ran")
            return [URL(fileURLWithPath: "/tmp/cancelled")]
        }

        let cancelledID = queue.jobs[1].id
        queue.cancel(cancelledID)
        XCTAssertEqual(queue.jobs[1].state, .cancelled)

        let done = await waitUntil { queue.jobs[0].state == .finished }
        XCTAssertTrue(done)
        // Give a wrongly-pumped second job a chance to run before asserting.
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(log.snapshot(), ["Slow-ran"],
                       "a cancelled-before-start job must never execute its write")
        XCTAssertEqual(queue.jobs[1].state, .cancelled)
    }

    /// Cancelling a RUNNING job says so at once, reaches the writer, and ends
    /// cancelled without running its completion. It used to keep its progress
    /// bar filling to the end, and then reveal the package it had written.
    func testCancelWhileRunningShowsCancellingStopsTheWriterAndSkipsCompletion() async {
        let queue = DCPJobQueue()
        final class Box: @unchecked Sendable { var finished = false; var sawCancel = false }
        let box = Box()

        queue.enqueueDCP(title: "Long", detail: "", outputURL: url("long"),
                         cancellableWrite: { report, cancellation in
                             for step in 0..<400 {
                                 if cancellation.isCancelled { box.sawCancel = true }
                                 try cancellation.check()
                                 report("Writing", Double(step) / 400)
                                 Thread.sleep(forTimeInterval: 0.01)
                             }
                             return [URL(fileURLWithPath: "/tmp/long")]
                         },
                         onFinish: { _ in box.finished = true })

        let started = await waitUntil { queue.jobs.first?.state == .running }
        XCTAssertTrue(started)
        let id = queue.jobs[0].id
        queue.cancel(id)
        XCTAssertEqual(queue.jobs[0].state, .cancelling, "said immediately, not when the writer lets go")
        XCTAssertFalse(queue.jobs[0].isTerminal)

        let done = await waitUntil { queue.jobs.first?.state == .cancelled }
        XCTAssertTrue(done, "the writer must stop at its next check")
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(box.sawCancel)
        XCTAssertFalse(box.finished, "a cancelled job never runs its completion")
    }

    // MARK: Cancel against the last step
    //
    // Cancel is a request and the write is on another thread: pressed while
    // the final step is finishing, it is recorded with nobody left to ask, and
    // the write returns a whole package. These jobs do exactly that — they
    // wait for the cancel and then return successfully without looking at it.

    private final class Gate: @unchecked Sendable {
        let reachedLastStep = DispatchSemaphore(value: 0)
        let cancelRequested = DispatchSemaphore(value: 0)
    }

    /// A destination of this test's own, removed afterwards.
    private func makeDestination() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("alphadcp-jobqueue-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    /// Run one job that writes `Package/ASSETMAP.xml` into `directory`, is
    /// cancelled when it has nothing left to check, and returns successfully.
    private func runJobCancelledAfterItsLastStep(into directory: URL,
                                                 finished: Box) async -> DCPJobQueue {
        let queue = DCPJobQueue()
        let gate = Gate()
        let package = directory.appendingPathComponent("Package")
        queue.enqueueDCP(title: "Race", detail: "", outputURL: package,
                         cancellableWrite: { _, cancellation in
                             cancellation.claimFolder(at: package)
                             try Data("new".utf8).write(to: package.appendingPathComponent("ASSETMAP.xml"))
                             gate.reachedLastStep.signal()
                             gate.cancelRequested.wait()
                             // No `check()`: the writer is past its last one.
                             return [package]
                         },
                         onFinish: { urls in finished.called = true; finished.urls = urls })

        await Task.detached { gate.reachedLastStep.wait() }.value
        queue.cancel(queue.jobs[0].id)
        XCTAssertEqual(queue.jobs[0].state, .cancelling)
        gate.cancelRequested.signal()
        let settled = await waitUntil { queue.jobs[0].isTerminal }
        XCTAssertTrue(settled)
        // Let a (wrongly) scheduled completion run before anything is asserted.
        try? await Task.sleep(nanoseconds: 100_000_000)
        return queue
    }

    // MARK: Quit while a job writes

    /// Start a job that makes its package folder, optionally writes into it,
    /// and then waits. The caller lets it go with `gate.cancelRequested`.
    private func startJobHoldingItsFolder(_ package: URL, writing: Bool) async -> (DCPJobQueue, Gate) {
        let queue = DCPJobQueue()
        let gate = Gate()
        queue.enqueueDCP(title: "Quit", detail: "", outputURL: package,
                         cancellableWrite: { _, cancellation in
                             cancellation.claimFolder(at: package)
                             if writing {
                                 try Data("new".utf8).write(to: package.appendingPathComponent("ASSETMAP.xml"))
                             }
                             gate.reachedLastStep.signal()
                             gate.cancelRequested.wait()
                             return [package]
                         },
                         onFinish: nil)
        await Task.detached { gate.reachedLastStep.wait() }.value
        return (queue, gate)
    }

    /// A quit ten seconds into an export left the package's folder, empty,
    /// on the drive. It goes with the quit.
    func testQuittingTakesAwayThePackageFolderStillEmpty() async throws {
        let package = try makeDestination().appendingPathComponent("Package")
        let (queue, gate) = await startJobHoldingItsFolder(package, writing: false)
        XCTAssertTrue(FileManager.default.fileExists(atPath: package.path))

        queue.discardEmptyFoldersOfTheRunningJob()
        XCTAssertFalse(FileManager.default.fileExists(atPath: package.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: package.deletingLastPathComponent().path),
                      "the destination is the operator's")

        gate.cancelRequested.signal()
        _ = await waitUntil { queue.jobs[0].isTerminal }
    }

    /// A package that has anything in it is left exactly as it is.
    func testQuittingLeavesAPackageThatHoldsSomething() async throws {
        let package = try makeDestination().appendingPathComponent("Package")
        let (queue, gate) = await startJobHoldingItsFolder(package, writing: true)

        queue.discardEmptyFoldersOfTheRunningJob()
        XCTAssertTrue(FileManager.default.fileExists(atPath: package.appendingPathComponent("ASSETMAP.xml").path))

        gate.cancelRequested.signal()
        _ = await waitUntil { queue.jobs[0].isTerminal }
    }

    /// A package is "being written" from the moment its job is queued
    /// until the job is over — what a waiting QC asks before it starts.
    func testAPackageIsBeingWrittenUntilItsJobIsOver() async throws {
        let package = try makeDestination().appendingPathComponent("Package")
        let other = package.deletingLastPathComponent().appendingPathComponent("Other")
        let (queue, gate) = await startJobHoldingItsFolder(package, writing: true)
        XCTAssertTrue(queue.isBeingWritten(package))
        XCTAssertTrue(queue.isBeingWritten(URL(fileURLWithPath: package.path + "/")), "however it is spelled")
        XCTAssertFalse(queue.isBeingWritten(other))

        gate.cancelRequested.signal()
        let over = await waitUntil { queue.jobs[0].isTerminal }
        XCTAssertTrue(over)
        XCTAssertFalse(queue.isBeingWritten(package))
    }

    /// The job ends Cancelled, its completion does not run, and the package
    /// it wrote is gone. It used to end Cancelled with the package on disk.
    func testAWriteThatFinishesAfterCancelIsCancelledAndItsFolderRemoved() async throws {
        let directory = try makeDestination()
        let finished = Box()
        let queue = await runJobCancelledAfterItsLastStep(into: directory, finished: finished)

        XCTAssertEqual(queue.jobs[0].state, .cancelled)
        XCTAssertFalse(finished.called, "a cancelled job never reveals or validates its package")
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: directory.appendingPathComponent("Package").path),
                       "a cancelled export leaves nothing behind")
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.path),
                      "the destination is the operator's, not the job's")
    }

    /// The same race over a folder that was already there: the job is still
    /// Cancelled, and the folder — with what was in it — is still there. A
    /// package being re-exported, or corrected in place, is never removed on
    /// a job's behalf.
    func testAFolderThatWasAlreadyThereIsNeverRemoved() async throws {
        let directory = try makeDestination()
        let package = directory.appendingPathComponent("Package")
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        let theirs = package.appendingPathComponent("picture.mxf")
        try Data("essence".utf8).write(to: theirs)

        let finished = Box()
        let queue = await runJobCancelledAfterItsLastStep(into: directory, finished: finished)

        XCTAssertEqual(queue.jobs[0].state, .cancelled)
        XCTAssertFalse(finished.called)
        XCTAssertEqual(try Data(contentsOf: theirs), Data("essence".utf8))
        XCTAssertTrue(FileManager.default.fileExists(atPath: package.path))
    }

    /// Claiming is creating: it answers false for anything already at the
    /// path — a folder holding something, or a file — and remembers only what
    /// it made.
    func testOnlyAFolderTheJobCreatedIsItsOwn() throws {
        let directory = try makeDestination()
        let existing = directory.appendingPathComponent("Existing")
        try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: true)
        try Data("theirs".utf8).write(to: existing.appendingPathComponent("ASSETMAP"))
        let file = directory.appendingPathComponent("AFile")
        try Data("x".utf8).write(to: file)
        let fresh = directory.appendingPathComponent("Deeper/Fresh")

        let cancellation = DCPJobQueue.Cancellation()
        XCTAssertFalse(cancellation.claimFolder(at: existing))
        XCTAssertFalse(cancellation.claimFolder(at: file))
        XCTAssertTrue(cancellation.claimFolder(at: fresh))
        XCTAssertFalse(cancellation.claimFolder(at: fresh), "claimed once, by whoever made it")
        XCTAssertEqual(cancellation.createdFolders.map(\.path), [fresh.standardizedFileURL.path])

        try Data("x".utf8).write(to: fresh.appendingPathComponent("CPL.xml"))
        cancellation.discardCreatedFolders(evenIfNotEmpty: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fresh.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fresh.deletingLastPathComponent().path),
                      "a parent made on the way is not the job's output")
        XCTAssertTrue(FileManager.default.fileExists(atPath: existing.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }

    // MARK: A folder that was there, empty
    //
    // The export window lets an existing EMPTY folder through without a
    // question, and creating it fails — so the job used to write into a
    // folder nobody had claimed, and a cancel left a partial package in it.

    /// An empty folder is taken over: what the job writes into it is the
    /// job's, the folder is not. A cancel empties it and leaves it.
    func testACancelledJobEmptiesAnEmptyFolderItTookOverAndLeavesTheFolder() async throws {
        let directory = try makeDestination()
        let package = directory.appendingPathComponent("Package")
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        // What the Finder leaves behind: there before the job, so it stays.
        try Data("finder".utf8).write(to: package.appendingPathComponent(".DS_Store"))

        let finished = Box()
        let queue = await runJobCancelledAfterItsLastStep(into: directory, finished: finished)

        XCTAssertEqual(queue.jobs[0].state, .cancelled)
        XCTAssertFalse(finished.called)
        XCTAssertTrue(FileManager.default.fileExists(atPath: package.path),
                      "the folder was there before the job and is not the job's to remove")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: package.path), [".DS_Store"],
                       "a cancelled export leaves nothing of its own behind")
        XCTAssertEqual(try Data(contentsOf: package.appendingPathComponent(".DS_Store")), Data("finder".utf8))
    }

    /// Taking over is decided once, on what the folder holds at that moment.
    func testAnEmptyFolderIsTakenOverOnceAndOnlyWhileEmpty() throws {
        let directory = try makeDestination()
        let empty = directory.appendingPathComponent("Empty")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        let occupied = directory.appendingPathComponent("Occupied")
        try FileManager.default.createDirectory(at: occupied.appendingPathComponent("Inner"),
                                                withIntermediateDirectories: true)

        let cancellation = DCPJobQueue.Cancellation()
        XCTAssertTrue(cancellation.claimFolder(at: empty))
        XCTAssertFalse(cancellation.claimFolder(at: empty), "taken over once")
        XCTAssertFalse(cancellation.claimFolder(at: occupied), "a subfolder is something")
        XCTAssertEqual(cancellation.adoptedFolders.map(\.path), [empty.standardizedFileURL.path])
        XCTAssertTrue(cancellation.createdFolders.isEmpty, "taken over is not created")

        // Another run finds it holding the first one's files, and keeps out.
        try Data("x".utf8).write(to: empty.appendingPathComponent("CPL.xml"))
        try FileManager.default.createDirectory(at: empty.appendingPathComponent("sub"),
                                                withIntermediateDirectories: true)
        XCTAssertFalse(DCPJobQueue.Cancellation().claimFolder(at: empty))

        cancellation.discardCreatedFolders(evenIfNotEmpty: true)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: empty.path), [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: occupied.appendingPathComponent("Inner").path))
    }

    /// A failed write keeps its partial package there too — and the folder,
    /// even when the write never put anything in it.
    func testAFailedJobLeavesAFolderItTookOverAsItIs() async throws {
        let directory = try makeDestination()
        let partial = directory.appendingPathComponent("Partial")
        let untouched = directory.appendingPathComponent("Untouched")
        for folder in [partial, untouched] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let queue = DCPJobQueue()
        queue.enqueueDCP(title: "Partial", detail: "", outputURL: partial,
                         cancellableWrite: { _, cancellation in
                             cancellation.claimFolder(at: partial)
                             try Data("x".utf8).write(to: partial.appendingPathComponent("CPL.xml"))
                             throw JobError()
                         })
        queue.enqueueDCP(title: "Untouched", detail: "", outputURL: untouched,
                         cancellableWrite: { _, cancellation in
                             cancellation.claimFolder(at: untouched)
                             throw JobError()
                         })
        let settled = await waitUntil { queue.jobs.allSatisfy(\.isTerminal) }
        XCTAssertTrue(settled)
        XCTAssertTrue(FileManager.default.fileExists(atPath: partial.appendingPathComponent("CPL.xml").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: untouched.path),
                      "an empty folder the operator made is not removed because a write failed")
    }

    /// Finished keeps its package; failed keeps a partial one (it is what
    /// there is to look at) but not the empty folder made ahead of a write
    /// that never began.
    func testFinishedAndFailedJobsKeepWhatTheyWrote() async throws {
        let directory = try makeDestination()
        let done = directory.appendingPathComponent("Done")
        let partial = directory.appendingPathComponent("Partial")
        let empty = directory.appendingPathComponent("Empty")
        let queue = DCPJobQueue()

        queue.enqueueDCP(title: "Done", detail: "", outputURL: done,
                         cancellableWrite: { _, cancellation in
                             cancellation.claimFolder(at: done)
                             return [done]
                         })
        queue.enqueueDCP(title: "Partial", detail: "", outputURL: partial,
                         cancellableWrite: { _, cancellation in
                             cancellation.claimFolder(at: partial)
                             try Data("x".utf8).write(to: partial.appendingPathComponent("CPL.xml"))
                             throw JobError()
                         })
        queue.enqueueDCP(title: "Empty", detail: "", outputURL: empty,
                         cancellableWrite: { _, cancellation in
                             cancellation.claimFolder(at: empty)
                             throw JobError()
                         })

        let settled = await waitUntil { queue.jobs.allSatisfy(\.isTerminal) }
        XCTAssertTrue(settled)
        XCTAssertEqual(queue.jobs.map(\.state),
                       [.finished, .failed("write failed"), .failed("write failed")])
        XCTAssertTrue(FileManager.default.fileExists(atPath: done.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: partial.appendingPathComponent("CPL.xml").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: empty.path))
    }

    // MARK: Progress coalescing

    /// The writer's progress callback fires per frame — a feature is hundreds
    /// of thousands of calls — so only ~10 Hz reaches the main actor. Phase
    /// changes and completion are always admitted, so no final state is lost.
    func testProgressThrottleCoalescesBurstButKeepsPhaseChangesAndCompletion() {
        let throttle = DCPJobQueue.ProgressThrottle()

        XCTAssertTrue(throttle.admit("Writing picture", 0.0), "first report is admitted")
        XCTAssertFalse(throttle.admit("Writing picture", 0.1),
                       "a same-phase burst within the window is dropped")
        XCTAssertFalse(throttle.admit("Writing picture", 0.2))
        XCTAssertTrue(throttle.admit("Writing picture", 1.0),
                      "completion is always admitted")
        XCTAssertTrue(throttle.admit("Hashing", 0.0),
                      "a phase change is always admitted")
    }
}

// MARK: - The QC verdict on the row
//
// Post-export validation reported only into the authoring panel's QC section,
// which sits below the fold of a long form. A validation that ran and passed
// was therefore indistinguishable from one that never ran — which is how "the
// ClairMeta check doesn't run after export" gets reported for a check that did.
// The queue is where the operator is looking when an export finishes.

@MainActor
final class DCPJobQueueQCTests: XCTestCase {

    private func queueWithJob(at url: URL) -> DCPJobQueue {
        let q = DCPJobQueue()
        q.enqueueDCP(title: "DCP", detail: "d", outputURL: url,
                     write: { _ in [url] })
        return q
    }

    func testTheVerdictLandsOnTheJobThatWroteThePackage() {
        let url = URL(fileURLWithPath: "/tmp/Pkg_OV")
        let q = queueWithJob(at: url)

        q.setQC(.done(valid: true, summary: "ClairMeta QC passed."), forPackageAt: url)

        XCTAssertEqual(q.jobs.first?.qc, .done(valid: true, summary: "ClairMeta QC passed."))
    }

    /// A trailing slash or a non-standardized path is still the same package —
    /// the panel is handed the URL the writer returned, not the one the queue
    /// was created with.
    func testAPathSpelledDifferentlyStillMatches() {
        let url = URL(fileURLWithPath: "/tmp/Pkg_OV")
        let q = queueWithJob(at: url)

        q.setQC(.running, forPackageAt: URL(fileURLWithPath: "/tmp/./Pkg_OV"))

        XCTAssertEqual(q.jobs.first?.qc, .running)
    }

    /// The address the writer hands back says "folder" (a trailing slash);
    /// the one the row keeps was made before the folder existed and does
    /// not. Standardising does not make them equal, so for a new package
    /// folder — every ordinary export — no verdict reached its row
    /// (seen on screen 2026-12-30).
    func testTheWritersFolderAddressIsTheRowsPackage() {
        let row = URL(fileURLWithPath: "/tmp/Pkg_OV", isDirectory: false)
        let written = URL(fileURLWithPath: "/tmp/Pkg_OV", isDirectory: true)
        XCTAssertNotEqual(row.standardizedFileURL, written.standardizedFileURL,
                          "what made the comparison fail")
        let q = queueWithJob(at: row)

        q.setQC(.waiting, forPackageAt: written)

        XCTAssertEqual(q.jobs.first?.qc, .waiting)
    }

    /// Re-exporting the same package must annotate the run just finished, not
    /// the one from ten minutes ago.
    func testTheNewestJobForAPackageWins() {
        let url = URL(fileURLWithPath: "/tmp/Pkg_OV")
        let q = queueWithJob(at: url)
        q.enqueueDCP(title: "DCP again", detail: "d", outputURL: url, write: { _ in [url] })

        q.setQC(.done(valid: false, summary: "2 error(s)."), forPackageAt: url)

        XCTAssertNil(q.jobs.first?.qc)
        XCTAssertEqual(q.jobs.last?.qc, .done(valid: false, summary: "2 error(s)."))
    }

    /// A tooling failure is not a package failure, and the row has to say which.
    func testAToolFailureIsDistinctFromAnInvalidPackage() {
        let url = URL(fileURLWithPath: "/tmp/Pkg_OV")
        let q = queueWithJob(at: url)

        q.setQC(.toolFailed("ClairMeta is not installed."), forPackageAt: url)

        XCTAssertEqual(q.jobs.first?.qc, .toolFailed("ClairMeta is not installed."))
    }

    func testAnUnknownPackageIsIgnoredRatherThanMisattributed() {
        let url = URL(fileURLWithPath: "/tmp/Pkg_OV")
        let q = queueWithJob(at: url)

        q.setQC(.running, forPackageAt: URL(fileURLWithPath: "/tmp/Other_OV"))

        XCTAssertNil(q.jobs.first?.qc)
    }
}
