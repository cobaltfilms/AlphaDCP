import AppKit
import Foundation
import AlphaSubDCPRead

// MARK: - A key destination that cannot be written, said before encoding
//
// An encrypted export checks, before any essence is written, that its content
// keys have somewhere to go (AlphaShared's `DCPKeyBundle.checkDestinations`).
// None reachable fails the export there and then. Some reachable and some not
// lets it go on — the keys will be saved — but an operator who chose a key
// folder for a reason (the lab's vault, the delivery drive) would otherwise
// learn hours later, from a warning under a finished export, that no copy is
// there. So the export stops and asks: Continue without that copy, or Stop.
//
// The question comes from the writer's thread, and the writer waits for the
// answer: `isCancelled` is asked right after it returns.

enum KeyDestinationQuestion {

    /// The question's text, for each destination that failed: where (the
    /// destination's own localized name, with its path) and why (the file
    /// system's own reason, which names files and folders).
    static func message(for failures: [(destination: String, reason: String)]) -> String {
        let lines = failures.map { "• \($0.destination): \($0.reason)" }
        return ([String(localized: "These key destinations failed the check made before encoding:")]
                + lines
                + [String(localized: "The content keys will be saved in the other destinations. Continue to export without a copy where it failed, or stop now, make that destination reachable or choose another, and export again.")])
            .joined(separator: "\n")
    }

    /// A failed destination as the question shows it.
    typealias Problem = (destination: String, reason: String)

    static func problems(_ failures: [DCPKeyBundle.KeyFileReport.Failure]) -> [Problem] {
        failures.map { (destination: $0.destination.displayName, reason: $0.reason) }
    }

    /// Asks on the main thread. True to go on.
    @MainActor
    static func ask(_ failures: [Problem]) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "A chosen key destination cannot take the content keys.")
        alert.informativeText = message(for: failures)
        alert.addButton(withTitle: String(localized: "Continue Export"))
        alert.addButton(withTitle: String(localized: "Stop Export"))
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// The question, asked when Export is pressed — before the job is queued,
    /// because behind other exports the job starts hours later, and a
    /// question nobody is there to answer holds the whole queue.
    ///
    /// Nil for Stop: nothing is queued. Otherwise the destinations the
    /// operator agreed to go on without, for the job's own `Asker(agreed:)`:
    /// when it starts it checks again, and asks only about a destination that
    /// was not failing now.
    @MainActor
    static func askBeforeQueuing(_ problems: [Problem],
                                 ask: @MainActor ([Problem]) -> Bool = { KeyDestinationQuestion.ask($0) })
        -> Set<String>? {
        guard !problems.isEmpty else { return [] }
        return ask(problems) ? Set(problems.map(\.destination)) : nil
    }

    /// Asks once per destination, from whatever thread the export runs on.
    ///
    /// An export can be told twice — by its own check before it encodes its
    /// sources, then by the writer's — and a destination the operator already
    /// agreed to go on without is not asked about again; a new one is.
    final class Asker: @unchecked Sendable {
        private let lock = NSLock()
        private var accepted: Set<String> = []
        private let ask: @MainActor ([Problem]) -> Bool
        private let stop: @MainActor () -> Void

        /// - Parameters:
        ///   - ask: shows the question; true to go on. The alert by default.
        ///   - stop: what "Stop" does — cancel the job, so the writer's next
        ///     `isCancelled` answers true.
        ///   - agreed: destinations the operator already agreed to go on
        ///     without — when Export was pressed (`askBeforeQueuing`).
        init(ask: @escaping @MainActor ([Problem]) -> Bool = { KeyDestinationQuestion.ask($0) },
             agreed: Set<String> = [],
             stop: @escaping @MainActor () -> Void) {
            self.ask = ask
            self.accepted = agreed
            self.stop = stop
        }

        /// For `DCPPackageWriter.Request.keyDestinationProblems`. Blocks the
        /// calling thread until the operator has answered.
        func tell(_ failures: [DCPKeyBundle.KeyFileReport.Failure]) {
            tell(problems: KeyDestinationQuestion.problems(failures))
        }

        func tell(problems: [Problem]) {
            lock.lock()
            let new = problems.filter { !accepted.contains($0.destination) }
            lock.unlock()
            guard !new.isEmpty else { return }
            let ask = self.ask
            let goOn = Self.onMain { ask(new) }
            if goOn {
                lock.lock()
                accepted.formUnion(new.map(\.destination))
                lock.unlock()
            } else {
                let stop = self.stop
                Self.onMain { stop() }
            }
        }

        /// Runs `body` on the main thread and waits for it. The callers are
        /// the export's own thread and the writer's (both detached tasks,
        /// holding no lock: the writer calls `keyDestinationProblems` between
        /// steps). Never the main thread, which would wait on itself.
        private static func onMain<T>(_ body: @escaping @MainActor () -> T) -> T {
            precondition(!Thread.isMainThread,
                         "the key-destination question waits for its answer: never ask it on the main thread")
            let result = AnswerBox<T>()
            let answered = DispatchSemaphore(value: 0)
            DispatchQueue.main.async {
                result.value = MainActor.assumeIsolated { body() }
                answered.signal()
            }
            answered.wait()
            return result.value!
        }
    }
}

// MARK: - The check made when Export is pressed
//
// Made while the operator is still there (`askBeforeQueuing`). It writes a
// file in each destination and reads it back, and a destination may be a
// folder on a share that has gone away: the write then answers after
// minutes, or never. So:
//
// - each folder is probed on a thread of its own — never the main thread,
//   and never the cooperative pool, which has about one thread per core and
//   is what the render queue writes its jobs on: a few probes parked there
//   stalled the exports;
// - at most one probe is in flight per folder. Export → Stop → Export on a
//   dead share joins the probe already waiting instead of parking another,
//   and the window says which folder it is still waiting for;
// - an answer is applied only if the request that asked is still the one
//   its window waits for (`KeyCheckSession`). Stopped, superseded by another
//   Export, or the window closed: nothing is asked and nothing is queued.

/// The probes of key destinations, one in flight per folder.
@MainActor
final class KeyDestinationProbes {
    typealias Destination = DCPKeyBundle.KeyFileDestination

    /// Why `destination` cannot take a key file for `package`, or nil when
    /// it can. Called on the probe's own thread; may block for as long as
    /// the volume takes to answer.
    typealias Probe = @Sendable (_ destination: Destination, _ package: URL) -> String?

    /// What a request's destinations answered.
    struct Outcome {
        /// The destinations that failed, when another passed.
        var problems: [KeyDestinationQuestion.Problem] = []
        /// Set when none passed: the export would fail the moment it starts.
        var failure: String?
    }

    static let shared = KeyDestinationProbes()

    private let probe: Probe
    /// Who waits for each place being probed (`place(of:package:)`).
    private var waiting: [String: [@MainActor (String?) -> Void]] = [:]
    /// Probes started since this was made — for the tests of the rule.
    private(set) var started = 0

    init(probe: @escaping Probe = KeyDestinationProbes.write) {
        self.probe = probe
    }

    /// The destinations `DCPKeyBundle.checkDestinations` probes for these
    /// settings, in its order.
    nonisolated static func destinations(of chosen: DCPKeyBundle.DigestDestinations) -> [Destination] {
        var all: [Destination] = []
        if chosen.besidePackage { all.append(.besidePackage) }
        if let folder = chosen.folder { all.append(.folder(folder)) }
        all.append(.keystore)
        return all
    }

    /// The folder a destination's probe writes in: what "the same
    /// destination" means. Beside two packages in one folder is one folder.
    /// Nil for this Mac's key store, which is one place, and local.
    nonisolated static func folder(of destination: Destination, package: URL) -> URL? {
        switch destination {
        case .besidePackage: return package.deletingLastPathComponent().standardizedFileURL
        case .folder(let url): return url.standardizedFileURL
        case .keystore: return nil
        }
    }

    /// The place a probe is in flight for: the folder's path.
    nonisolated static func place(of destination: Destination, package: URL) -> String {
        folder(of: destination, package: package)?.path ?? "this Mac's content key store"
    }

    /// The places with a probe in flight.
    var placesInFlight: Set<String> { Set(waiting.keys) }

    /// Ask whether `destination` can take a key file. The one-in-flight
    /// rule: a folder already being probed is not probed again — this
    /// request joins the probe in flight and gets its answer. False then;
    /// true when a probe was started.
    @discardableResult
    func ask(_ destination: Destination, package: URL,
             answer: @escaping @MainActor (String?) -> Void) -> Bool {
        let key = Self.place(of: destination, package: package)
        if waiting[key] != nil {
            waiting[key]?.append(answer)
            return false
        }
        waiting[key] = [answer]
        started += 1
        let probe = self.probe
        let thread = Thread { [weak self] in
            let reason = probe(destination, package)
            // As a block of the run loop, not of the main dispatch queue:
            // the answer puts up a question, and a modal alert shown from
            // inside a main-queue block holds that queue — every main-actor
            // task, the render queue's progress among them — until it is
            // answered.
            RunLoop.main.perform(inModes: [.common]) {
                MainActor.assumeIsolated { self?.finished(key, reason) }
            }
        }
        thread.name = "key-destination-probe"
        thread.qualityOfService = .userInitiated
        thread.start()
        return true
    }

    private func finished(_ key: String, _ reason: String?) {
        let answers = waiting.removeValue(forKey: key) ?? []
        for answer in answers { answer(reason) }
    }

    /// Check every destination of a request, each through its folder's one
    /// probe; `done` once all have answered, on the main thread, never
    /// before this returns. Returns the folders this request waits for
    /// whose probe was already in flight; `answered` tells when each of
    /// those has answered.
    @discardableResult
    func check(package: URL, destinations chosen: DCPKeyBundle.DigestDestinations,
               answered: @escaping @MainActor (URL) -> Void = { _ in },
               done: @escaping @MainActor (Outcome) -> Void) -> [URL] {
        let all = Self.destinations(of: chosen)
        var reasons = [String?](repeating: nil, count: all.count)
        var missing = all.count
        var joined: [URL] = []
        for (index, destination) in all.enumerated() {
            let folder = Self.folder(of: destination, package: package)
            let started = ask(destination, package: package) { reason in
                reasons[index] = reason
                missing -= 1
                if let folder { answered(folder) }
                guard missing == 0 else { return }
                done(Self.outcome(all.indices.map { (all[$0], reasons[$0]) }))
            }
            if !started, let folder { joined.append(folder) }
        }
        return joined
    }

    /// What the answers add up to — `DCPKeyBundle.checkDestinations`' own
    /// rule: the ones that failed when another passed, and the error it
    /// throws when none did.
    nonisolated static func outcome(_ answers: [(destination: Destination, reason: String?)]) -> Outcome {
        let failed = answers.compactMap { answer in
            answer.reason.map { (destination: answer.destination.displayName, reason: $0) }
        }
        guard failed.count == answers.count, !answers.isEmpty else { return Outcome(problems: failed) }
        let error = DCPKeyBundle.KeyFileError.notSaved(
            reasons: failed.map { "\($0.destination): \($0.reason)" }, left: .nothing)
        return Outcome(failure: error.localizedDescription)
    }

    /// The real probe: AlphaShared's own check, asked about one destination.
    /// (It always tries this Mac's key store as well, which is local.)
    nonisolated static let write: Probe = { destination, package in
        let only: DCPKeyBundle.DigestDestinations
        switch destination {
        case .besidePackage: only = .init(besidePackage: true, folder: nil)
        case .folder(let url): only = .init(besidePackage: false, folder: url)
        case .keystore: only = .init(besidePackage: false, folder: nil)
        }
        do {
            return try DCPKeyBundle.checkDestinations(besides: package, destinations: only)
                .first { $0.destination == destination }?.reason
        } catch DCPKeyBundle.KeyFileError.notSaved(let reasons, _) {
            // Neither this destination nor the key store: this one's reason.
            let prefix = destination.displayName + ": "
            return reasons.first { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }
                ?? reasons.joined(separator: "\n")
        } catch {
            return error.localizedDescription
        }
    }
}

/// Which key-destination check an Export window is waiting for.
///
/// A check can outlive what asked for it — its answer comes after Stop,
/// after another Export, after the window was closed. It is applied once,
/// and only while the request that asked is still the one waited for.
@MainActor
final class KeyCheckSession: ObservableObject {
    /// The request waited for, if any.
    @Published private(set) var current: UUID?
    /// The folders this request waits for whose probe was started by an
    /// earlier one and has not answered yet.
    @Published private(set) var stillChecking: [URL] = []

    var isChecking: Bool { current != nil }

    /// Export was pressed: a new request, which replaces any earlier one.
    func begin() -> UUID {
        let request = UUID()
        current = request
        stillChecking = []
        return request
    }

    /// Stop was pressed, or the window closed: no answer is waited for.
    func abandon() {
        current = nil
        stillChecking = []
    }

    /// An answer came for `request`. True — once — when it is still the
    /// request waited for; false when it was stopped, replaced or abandoned.
    func accept(_ request: UUID) -> Bool {
        guard current == request else { return false }
        current = nil
        stillChecking = []
        return true
    }

    /// Check a request's destinations and `apply` the answer — only if this
    /// request is still current when it comes, and the window that owns
    /// this session still exists.
    func check(package: URL, destinations: DCPKeyBundle.DigestDestinations,
               using probes: KeyDestinationProbes? = nil,
               apply: @escaping @MainActor (KeyDestinationProbes.Outcome) -> Void) {
        let request = begin()
        stillChecking = (probes ?? .shared).check(
            package: package, destinations: destinations,
            answered: { [weak self] folder in
                guard let self, self.current == request else { return }
                self.stillChecking.removeAll { $0 == folder }
            },
            done: { [weak self] outcome in
                guard let self, self.accept(request) else { return }
                apply(outcome)
            })
    }

    /// What the window says while it waits on a probe it did not start.
    var stillCheckingNote: String? {
        guard isChecking, let folder = stillChecking.first else { return nil }
        let path = (folder.path as NSString).abbreviatingWithTildeInPath
        return String(localized: "Still checking “\(path)”: the check started earlier has not answered yet.")
    }
}

/// The answer handed back from the main thread to the waiting export.
private final class AnswerBox<T>: @unchecked Sendable {
    var value: T?
}
