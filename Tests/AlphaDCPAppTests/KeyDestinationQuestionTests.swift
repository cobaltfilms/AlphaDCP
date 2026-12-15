import XCTest
import AlphaSubDCPRead
@testable import AlphaDCPApp

/// An encrypted export whose chosen key destination cannot be written says so
/// before it encodes, and can be stopped there; an export whose key files
/// could not all be undone says where they are rather than "Cancelled".
@MainActor
final class KeyDestinationQuestionTests: XCTestCase {

    private func waitUntil(_ condition: @escaping @MainActor () -> Bool,
                           timeout: TimeInterval = 10) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return condition()
    }

    private let vault: KeyDestinationQuestion.Problem =
        (destination: "in the key folder “/Volumes/Vault/keys”", reason: "The volume is not mounted.")

    /// Where and why, as the shared code words them: the path is never lost.
    func testTheQuestionNamesEachDestinationAndWhy() {
        let text = KeyDestinationQuestion.message(for: [vault])
        XCTAssertTrue(text.contains("/Volumes/Vault/keys"), text)
        XCTAssertTrue(text.contains("The volume is not mounted."), text)
    }

    /// Continue is remembered per destination: the export's own check and the
    /// writer's do not ask twice about the same one, but a new one is asked.
    func testContinueIsAskedOncePerDestination() async {
        final class Count: @unchecked Sendable { var asked: [[String]] = []; var stopped = false }
        let count = Count()
        let asker = KeyDestinationQuestion.Asker(ask: { problems in
            count.asked.append(problems.map(\.destination)); return true
        }, stop: { count.stopped = true })
        let vault = self.vault
        let beside: KeyDestinationQuestion.Problem = (destination: "beside the package", reason: "Read-only volume.")
        // From the export's thread, as in an export: never the main thread.
        await Task.detached {
            asker.tell(problems: [vault])
            asker.tell(problems: [vault])
            asker.tell(problems: [vault, beside])
            asker.tell(problems: [])
        }.value
        XCTAssertEqual(count.asked, [[vault.destination], [beside.destination]])
        XCTAssertFalse(count.stopped)
    }

    /// Asked when Export is pressed: Stop queues nothing, and what was
    /// agreed to then is not asked again when the job starts — a destination
    /// that has failed since is.
    func testTheQuestionIsAskedBeforeQueuingAndNotAgainWhenTheJobStarts() async {
        XCTAssertNil(KeyDestinationQuestion.askBeforeQueuing([vault], ask: { _ in false }),
                     "Stop: nothing to queue")
        XCTAssertEqual(KeyDestinationQuestion.askBeforeQueuing([], ask: { _ in
            XCTFail("nothing failed, nothing asked"); return false
        }), [])
        let agreed = KeyDestinationQuestion.askBeforeQueuing([vault], ask: { _ in true })
        XCTAssertEqual(agreed, [vault.destination])

        final class Count: @unchecked Sendable { var asked: [[String]] = []; var stopped = false }
        let count = Count()
        let atStart = KeyDestinationQuestion.Asker(ask: { problems in
            count.asked.append(problems.map(\.destination)); return false
        }, agreed: agreed ?? [], stop: { count.stopped = true })
        let vault = self.vault
        let beside: KeyDestinationQuestion.Problem = (destination: "beside the package", reason: "Read-only volume.")
        // From the job's thread, as in an export: never the main thread.
        await Task.detached { atStart.tell(problems: [vault]) }.value
        XCTAssertEqual(count.asked, [], "the same destination, already answered")
        XCTAssertFalse(count.stopped)
        await Task.detached { atStart.tell(problems: [vault, beside]) }.value
        XCTAssertEqual(count.asked, [[beside.destination]], "failed since: asked")
        XCTAssertTrue(count.stopped)
    }

    /// Stop, answered while the job waits on its own thread, ends the job as
    /// a Cancel from its row would: Cancelled, and no completion.
    func testStopFromInsideTheJobCancelsIt() async {
        let queue = DCPJobQueue()
        final class Box: @unchecked Sendable { var finished = false; var reachedEssence = false }
        let box = Box()
        let vault = self.vault
        queue.enqueueDCP(title: "Encrypted", detail: "", outputURL: URL(fileURLWithPath: "/tmp/encrypted"),
                         cancellableWrite: { _, cancellation in
                             let asker = KeyDestinationQuestion.Asker(ask: { _ in false },
                                                                      stop: { queue.cancelRunning(cancellation) })
                             asker.tell(problems: [vault])
                             try cancellation.check()
                             box.reachedEssence = true
                             return [URL(fileURLWithPath: "/tmp/encrypted")]
                         },
                         onFinish: { _ in box.finished = true })
        let done = await waitUntil { queue.jobs.first?.isTerminal == true }
        XCTAssertTrue(done)
        XCTAssertEqual(queue.jobs.first?.state, .cancelled)
        XCTAssertFalse(box.reachedEssence, "nothing is encoded after Stop")
        XCTAssertFalse(box.finished)
    }

    /// A cancel whose undo left key files behind is reported with the
    /// error's own sentence, not as a plain Cancelled.
    func testACancelThatLeftKeyFilesBehindIsReported() async {
        let queue = DCPJobQueue()
        let error = DCPKeyBundle.KeyFileError.undoIncomplete(underlying: CancellationError(), leftovers: [])
        queue.enqueueDCP(title: "Encrypted", detail: "", outputURL: URL(fileURLWithPath: "/tmp/encrypted"),
                         cancellableWrite: { _, cancellation in
                             while !cancellation.isCancelled { Thread.sleep(forTimeInterval: 0.01) }
                             throw error
                         })
        let started = await waitUntil { queue.jobs.first?.state == .running }
        XCTAssertTrue(started)
        queue.cancel(queue.jobs[0].id)
        let done = await waitUntil { queue.jobs.first?.isTerminal == true }
        XCTAssertTrue(done)
        XCTAssertEqual(queue.jobs.first?.state, .failed(error.localizedDescription))
        XCTAssertNil(DCPJobQueue.keyFileLeftovers(CancellationError()), "a plain cancel stays Cancelled")
    }

    // MARK: The check made when Export is pressed

    /// A key folder on a share that has gone away: the write parks until the
    /// volume gives up — here, until `release()`. Every other place answers
    /// at once. Nothing is written anywhere.
    private final class DeadShare: @unchecked Sendable {
        static let reason = "The volume is not mounted."
        let folder = URL(fileURLWithPath: "/Volumes/Vault/keys")
        private let gate = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var parkedCount = 0

        /// How many threads were parked on the share.
        var parked: Int {
            lock.lock(); defer { lock.unlock() }
            return parkedCount
        }

        func probe(_ destination: DCPKeyBundle.KeyFileDestination, _ package: URL) -> String? {
            guard case .folder(let url) = destination, url.standardizedFileURL == folder else { return nil }
            lock.lock(); parkedCount += 1; lock.unlock()
            gate.wait()
            return Self.reason
        }

        func release() { gate.signal() }
    }

    private let package = URL(fileURLWithPath: "/Volumes/Delivery/AQuietSea_SMPTE_OV")

    /// At most one probe in flight per folder: Export → Stop → Export on a
    /// dead share joins the probe parked on it, and parks no other thread.
    func testAFolderIsProbedOnceHoweverOftenExportIsPressed() async {
        let share = DeadShare()
        let probes = KeyDestinationProbes(probe: { share.probe($0, $1) })
        var answers: [String?] = []
        XCTAssertTrue(probes.ask(.folder(share.folder), package: package) { answers.append($0) },
                      "the first press starts the probe")
        XCTAssertFalse(probes.ask(.folder(share.folder), package: package) { answers.append($0) },
                       "the second joins it")
        // The same folder, spelled another way.
        XCTAssertFalse(probes.ask(.folder(URL(fileURLWithPath: "/Volumes/Vault/other/../keys")),
                                  package: package) { answers.append($0) })
        XCTAssertEqual(probes.started, 1)
        XCTAssertEqual(probes.placesInFlight, ["/Volumes/Vault/keys"])

        // Another folder is not held up behind the parked one.
        var other: [String?] = ["not answered"]
        XCTAssertTrue(probes.ask(.folder(URL(fileURLWithPath: "/Volumes/Other/keys")), package: package) {
            other = [$0]
        })
        let answeredOther = await waitUntil { other == [nil] }
        XCTAssertTrue(answeredOther)
        XCTAssertEqual(answers.count, 0, "the share has not answered")
        XCTAssertEqual(share.parked, 1)
        XCTAssertEqual(probes.placesInFlight, ["/Volumes/Vault/keys"])

        share.release()
        let answered = await waitUntil { answers.count == 3 }
        XCTAssertTrue(answered)
        XCTAssertEqual(answers, [DeadShare.reason, DeadShare.reason, DeadShare.reason])
        XCTAssertEqual(share.parked, 1, "three requests, one thread on the share")
        XCTAssertTrue(probes.placesInFlight.isEmpty)

        // Answered: the next press asks the folder again.
        share.release()
        XCTAssertTrue(probes.ask(.folder(share.folder), package: package) { answers.append($0) })
        let again = await waitUntil { answers.count == 4 }
        XCTAssertTrue(again)
        XCTAssertEqual(share.parked, 2)
    }

    /// The "only if still current" decision: an answer is applied once, to
    /// the request still waited for — not after Stop, not to a request
    /// another press replaced, not after the window closed.
    func testAnAnswerIsAppliedOnlyToTheRequestStillWaitedFor() {
        let session = KeyCheckSession()
        XCTAssertFalse(session.isChecking)
        let first = session.begin()
        let second = session.begin()            // Export again before the answer
        XCTAssertFalse(session.accept(first), "replaced")
        XCTAssertTrue(session.isChecking, "a stale answer does not end the wait")
        XCTAssertTrue(session.accept(second))
        XCTAssertFalse(session.isChecking)
        XCTAssertFalse(session.accept(second), "applied once")

        let third = session.begin()
        session.abandon()                       // Stop, or the window closed
        XCTAssertFalse(session.isChecking)
        XCTAssertFalse(session.accept(third))
        XCTAssertFalse(session.accept(UUID()), "never asked")
    }

    /// The whole of it: Export on a dead share, Stop, Export again — and a
    /// second window, closed while it waits. When the share answers, one
    /// request is applied: the one still waited for. A closed window queues
    /// nothing.
    func testAStoppedCheckOrAClosedWindowQueuesNothingWhenTheAnswerComes() async {
        let share = DeadShare()
        let probes = KeyDestinationProbes(probe: { share.probe($0, $1) })
        let chosen = DCPKeyBundle.DigestDestinations(besidePackage: true, folder: share.folder)
        var queued: [String] = []
        var outcomes: [KeyDestinationProbes.Outcome] = []

        let window = KeyCheckSession()
        window.check(package: package, destinations: chosen, using: probes) { _ in queued.append("stopped") }
        XCTAssertTrue(window.isChecking)
        XCTAssertNil(window.stillCheckingNote, "this press started every probe it waits for")
        // Beside the package and the key store answer; the share does not.
        let parked = await waitUntil { probes.placesInFlight == ["/Volumes/Vault/keys"] }
        XCTAssertTrue(parked)
        XCTAssertTrue(window.isChecking)
        window.abandon()                        // Stop
        XCTAssertFalse(window.isChecking)

        window.check(package: package, destinations: chosen, using: probes) { outcome in
            queued.append("pressed again")
            outcomes.append(outcome)
        }
        XCTAssertEqual(window.stillChecking, [share.folder], "joined, and said")
        XCTAssertTrue(window.stillCheckingNote?.contains("/Volumes/Vault/keys") ?? false,
                      window.stillCheckingNote ?? "nil")

        var closed: KeyCheckSession? = KeyCheckSession()
        closed?.check(package: package, destinations: chosen, using: probes) { _ in queued.append("closed") }
        closed?.abandon()                       // the window's onDisappear
        closed = nil

        XCTAssertEqual(share.parked, 1, "three presses, one thread on the share")
        XCTAssertEqual(queued, [])
        share.release()
        let done = await waitUntil { probes.placesInFlight.isEmpty && !queued.isEmpty }
        XCTAssertTrue(done)
        XCTAssertEqual(queued, ["pressed again"])
        XCTAssertFalse(window.isChecking)
        XCTAssertNil(window.stillCheckingNote)
        // What it is told: the share failed, the other places took the keys.
        XCTAssertEqual(outcomes.map(\.failure), [nil])
        XCTAssertEqual(outcomes.first?.problems.map(\.reason), [DeadShare.reason])
        XCTAssertEqual(share.parked, 1)
    }

    /// The answers add up as the shared check's own do: the destinations
    /// that failed when another passed; a failure when none did.
    func testTheAnswersOfEachDestinationAddUpToTheSharedChecksOutcome() {
        let folder = URL(fileURLWithPath: "/Volumes/Vault/keys")
        var outcome = KeyDestinationProbes.outcome([(.besidePackage, nil),
                                                    (.folder(folder), "The volume is not mounted."),
                                                    (.keystore, nil)])
        XCTAssertNil(outcome.failure)
        XCTAssertEqual(outcome.problems.map(\.reason), ["The volume is not mounted."])
        XCTAssertTrue(outcome.problems.first?.destination.contains("/Volumes/Vault/keys") ?? false)

        outcome = KeyDestinationProbes.outcome([(.besidePackage, nil), (.keystore, nil)])
        XCTAssertNil(outcome.failure)
        XCTAssertTrue(outcome.problems.isEmpty)

        outcome = KeyDestinationProbes.outcome([(.besidePackage, "Read-only volume."), (.keystore, "Disk full.")])
        XCTAssertTrue(outcome.problems.isEmpty)
        XCTAssertTrue(outcome.failure?.contains("Read-only volume.") ?? false, outcome.failure ?? "nil")
        XCTAssertTrue(outcome.failure?.contains("Disk full.") ?? false, outcome.failure ?? "nil")

        XCTAssertEqual(KeyDestinationProbes.destinations(of: .init(besidePackage: false, folder: folder)),
                       [.folder(folder), .keystore])
        XCTAssertEqual(KeyDestinationProbes.destinations(of: .init(besidePackage: true, folder: nil)),
                       [.besidePackage, .keystore])
        // Beside two packages in one folder is one folder to probe.
        XCTAssertEqual(KeyDestinationProbes.place(of: .besidePackage, package: package), "/Volumes/Delivery")
        XCTAssertEqual(KeyDestinationProbes.place(
            of: .besidePackage, package: URL(fileURLWithPath: "/Volumes/Delivery/AQuietSea_SMPTE_VF")),
                       "/Volumes/Delivery")
        XCTAssertNil(KeyDestinationProbes.folder(of: .keystore, package: package))
    }
}
