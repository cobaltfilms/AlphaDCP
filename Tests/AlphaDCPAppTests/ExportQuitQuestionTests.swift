import XCTest
@testable import AlphaDCPApp

/// Quit asked about unsaved changes only: with an export running it went
/// straight ahead and the export was lost. What there is to lose is read from
/// the queue, so it can be checked without an alert on screen.
@MainActor
final class ExportQuitQuestionTests: XCTestCase {

    private func job(_ title: String, _ state: DCPJobQueue.Job.State) -> DCPJobQueue.Job {
        var job = DCPJobQueue.Job(title: title, detail: "SMPTE",
                                  outputURL: URL(fileURLWithPath: "/tmp/\(title)"))
        job.state = state
        return job
    }

    func testAnEmptyQueueAsksNothing() {
        XCTAssertNil(ExportQuitQuestion(jobs: []))
    }

    /// What is on disk, what was given up and what is being given up have
    /// nothing left to lose.
    func testFinishedCancelledAndFailedJobsAskNothing() {
        let jobs = [job("A", .finished), job("B", .cancelled),
                    job("C", .failed("disk full")), job("D", .cancelling)]
        XCTAssertNil(ExportQuitQuestion(jobs: jobs))
    }

    func testARunningExportIsNamed() throws {
        let question = try XCTUnwrap(ExportQuitQuestion(jobs: [job("DCP · Feature", .running)]))
        XCTAssertEqual(question.running, "DCP · Feature")
        XCTAssertEqual(question.waiting, 0)
        XCTAssertTrue(question.informativeText.contains("DCP · Feature"), question.informativeText)
        XCTAssertFalse(question.informativeText.contains("waiting"), question.informativeText)
    }

    func testTheExportsWaitingBehindItAreCounted() throws {
        let jobs = [job("Done", .finished), job("Feature", .running),
                    job("Trailer", .waiting), job("Teaser", .waiting)]
        let question = try XCTUnwrap(ExportQuitQuestion(jobs: jobs))
        XCTAssertEqual(question.running, "Feature")
        XCTAssertEqual(question.waiting, 2)
        XCTAssertTrue(question.informativeText.contains("Feature"), question.informativeText)
        XCTAssertTrue(question.informativeText.contains("2"), question.informativeText)
    }

    /// A paused queue writes nothing, and quitting still drops what waits.
    func testExportsWaitingOnAPausedQueueAreAskedAbout() throws {
        let question = try XCTUnwrap(ExportQuitQuestion(jobs: [job("Trailer", .waiting)]))
        XCTAssertNil(question.running)
        XCTAssertEqual(question.waiting, 1)
        XCTAssertNotEqual(question.messageText,
                          ExportQuitQuestion(jobs: [job("Feature", .running)])?.messageText)
        XCTAssertTrue(question.informativeText.contains("1"), question.informativeText)
    }

    /// The question reads the live queue: a job that has been queued is
    /// asked about, and the queue's own rows are what it counts.
    func testTheQueueItselfIsRead() throws {
        let queue = DCPJobQueue()
        queue.setPaused(true)
        queue.enqueueDCP(title: "Waiting", detail: "SMPTE",
                         outputURL: URL(fileURLWithPath: "/tmp/Waiting"),
                         write: { _ in [] })
        let question = try XCTUnwrap(ExportQuitQuestion(jobs: queue.jobs))
        XCTAssertEqual(question.waiting, 1)
        // Nothing may be left queued behind a test.
        if let id = queue.jobs.first?.id { queue.cancel(id) }
        XCTAssertNil(ExportQuitQuestion(jobs: queue.jobs))
    }
}
