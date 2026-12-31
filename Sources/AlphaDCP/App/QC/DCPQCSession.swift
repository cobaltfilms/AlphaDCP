import AppKit
import SwiftUI
import AlphaSubDCPRead

// MARK: - The QC run, wherever it was started from
//
// One QC at a time for the whole app: the Quality Control window, the
// Quality Control section of the main window and the QC after an export all
// start it here and all show the same run, with the same progress. Every run
// writes its HTML report beside the package it checked.
//
// A check asked by hand while one runs is refused (its buttons are off). The
// check after an export is not: the export has finished and nobody is there
// to ask again, so it waits its turn. Until 2026-12-30 it was dropped with a
// line in the export window, and a short package exported while a feature
// was still being checked was never checked at all.

@MainActor
final class DCPQCSession: ObservableObject {

    static let shared = DCPQCSession()

    enum Phase: Equatable {
        case idle
        case running
        case finished
        case cancelled
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var packageURL: URL?
    @Published private(set) var progress = QCProgress()
    @Published private(set) var estimate = QCTimeEstimate()
    @Published private(set) var startedAt: Date?
    @Published private(set) var finishedAt: Date?
    @Published private(set) var report: DCPValidator.Report?
    /// Where the report was written beside the package.
    @Published private(set) var savedReportURL: URL?
    /// Why it could not be written there.
    @Published private(set) var saveError: String?
    /// What happened with the content keys of an encrypted package.
    @Published private(set) var keysNote: String?
    /// True when the package is encrypted and some essence could not be
    /// opened for want of a key.
    @Published private(set) var keysMissing = false

    var isRunning: Bool { phase == .running }

    /// What checks a package: ClairMeta and AlphaDCP's own checks. Tests put
    /// a stub here in place of the external tool.
    typealias Runner = @Sendable (_ packageURL: URL, _ deep: Bool, _ contentKeys: [Data],
                                  _ progress: QCProgressSink) async throws -> DCPValidator.Report
    var runner: Runner = { packageURL, deep, keys, progress in
        try await TimedTextFontQC.checked(packageURL: packageURL, deep: deep, contentKeys: keys,
                                          progress: progress)
    }

    /// The family of checks the report shows, chosen from the QC matrix;
    /// nil shows them all.
    @Published var focusedFamily: DCPQCFamily?

    /// For off-screen renders of the QC views only (tests): shows `phase`
    /// with made-up values, without running, reading or writing anything.
    /// Never called by the app; a real run sets these itself.
    func showForRender(phase: Phase, packageURL: URL?, progress: QCProgress = QCProgress(),
                       estimate: QCTimeEstimate = QCTimeEstimate(), startedAt: Date? = nil,
                       report: DCPValidator.Report? = nil, savedReportURL: URL? = nil,
                       saveError: String? = nil, keysNote: String? = nil) {
        self.phase = phase
        self.packageURL = packageURL
        self.progress = progress
        self.estimate = estimate
        self.startedAt = startedAt
        self.report = report
        self.savedReportURL = savedReportURL
        self.saveError = saveError
        self.keysNote = keysNote
    }

    private var task: Task<Void, Never>?
    /// Which run the session is showing: a run's late ending — a checker
    /// whose own child tool kept its output open after a cancel — does not
    /// touch the session once it shows another, or the cancel.
    private var runID = 0
    /// What the running check's starter asked to hear on a cancel.
    private var cancelHandler: (() -> Void)?
    private var ticker: Timer?
    private var sink: QCProgressSink?

    /// A check after an export that found another one running.
    private struct Waiting {
        let packageURL: URL
        let deep: Bool
        let sessionKeys: [UUID: Data]
        let projectID: UUID?
        let isStale: () -> Bool
        let record: (DCPJobQueue.Job.QC) -> Void
        let onFinish: ((DCPValidator.Report, URL?) -> Void)?
    }
    private var waiting: [Waiting] = []
    /// The packages whose check after export is waiting, in order.
    @Published private(set) var waitingPackages: [URL] = []

    /// The run on show was started by an export: its verdict is on its
    /// queue row as well as here.
    private var afterExport = false
    /// The project the run on show was asked for — the one whose export
    /// started it, or whose imported package it checks. Nil for a package
    /// chosen by hand, which belongs to no project.
    private var resultOwner: UUID?

    /// Checks `packageURL` and writes its report beside it.
    ///
    /// - Parameters:
    ///   - deep: every picture frame and the content of every subtitle track
    ///     file, rather than structure and a sample.
    ///   - sessionKeys: keys already in hand (the open project's).
    ///   - askForKeys: ask for a key file when an encrypted package's keys are
    ///     not found. Off for the QC after an export, whose keys were just
    ///     written beside the package.
    ///   - owner: the project this package is the open one's — its imported
    ///     package. Nil for any other package.
    ///   - onFinish: called with the report (not for a cancelled run).
    ///   - onCancel: called once a cancelled run has stopped.
    /// - Returns: false when a check is already running: this one did not start.
    @discardableResult
    func start(packageURL: URL, deep: Bool, sessionKeys: [UUID: Data] = [:],
               askForKeys: Bool = true, owner: UUID? = nil,
               onFinish: ((DCPValidator.Report, URL?) -> Void)? = nil,
               onCancel: (() -> Void)? = nil) -> Bool {
        guard !isRunning else { return false }
        afterExport = false
        resultOwner = owner
        self.packageURL = packageURL
        focusedFamily = nil
        report = nil
        savedReportURL = nil
        saveError = nil
        keysNote = nil
        keysMissing = false
        finishedAt = nil
        estimate = QCTimeEstimate()
        let sink = QCProgressSink(deep: deep)
        self.sink = sink
        progress = sink.snapshot
        phase = .running
        startedAt = Date()

        // The keys first, on the main actor: asking is a panel.
        sink.setStage(.keys, .running)
        let keys = resolveKeys(packageURL: packageURL, sessionKeys: sessionKeys, askForKeys: askForKeys)
        sink.setStage(.keys, .done)

        startTicker()
        runID += 1
        let id = runID
        cancelHandler = onCancel
        let runner = runner
        task = Task { [weak self] in
            do {
                let report = try await runner(packageURL, deep, Array(keys.values), sink)
                guard let self, self.runID == id else { return }
                self.finish(report, packageURL: packageURL, onFinish: onFinish)
            } catch where !(error is CancellationError) {
                // Not a cancel: a check that could not run says so as a
                // report, never as "cancelled".
                guard let self, self.runID == id else { return }
                self.finish(DCPValidator.Report(packageName: packageURL.lastPathComponent,
                                                toolError: error.localizedDescription,
                                                toolFailed: true, deepAnalysisRan: deep),
                            packageURL: packageURL, onFinish: onFinish)
            } catch {
                guard let self, self.runID == id else { return }
                self.markCancelled()
            }
        }
        return true
    }

    /// The QC after an export, on the package just written: its keys were
    /// written beside it, so nothing is asked. What becomes of it goes on the
    /// queue row that wrote the package through `record` — running, its
    /// verdict, or cancelled. Before #40 a cancelled run never said so, and the
    /// row went on reading "Validating with ClairMeta…" for good.
    /// - Parameters:
    ///   - projectID: the project whose export wrote the package.
    ///   - isStale: asked when a waiting check's turn comes — true when the
    ///     package is being written again, and that export asks for its own.
    /// - Returns: false when a check is already running: this one waits its
    ///   turn and its row says so (`startNextWaiting`).
    @discardableResult
    func startAfterExport(packageURL: URL, deep: Bool, sessionKeys: [UUID: Data],
                          projectID: UUID? = nil,
                          isStale: @escaping () -> Bool = { false },
                          record: @escaping (DCPJobQueue.Job.QC) -> Void,
                          onFinish: ((DCPValidator.Report, URL?) -> Void)? = nil) -> Bool {
        guard !isRunning else {
            record(.waiting)
            waiting.append(Waiting(packageURL: packageURL, deep: deep, sessionKeys: sessionKeys,
                                   projectID: projectID, isStale: isStale,
                                   record: record, onFinish: onFinish))
            waitingPackages = waiting.map(\.packageURL)
            return false
        }
        record(.running)
        let started = start(packageURL: packageURL, deep: deep, sessionKeys: sessionKeys, askForKeys: false,
                            owner: projectID,
                            onFinish: { report, saved in
                                record(report.toolError.map { .toolFailed($0) }
                                       ?? .done(valid: report.valid, summary: QCWording.sentence(report)))
                                onFinish?(report, saved)
                            },
                            onCancel: { record(.cancelled) })
        afterExport = started
        return started
    }

    /// Stops the run: ClairMeta's process and the picture read. Cancelling
    /// the task sends the process its termination there and then (the
    /// checker's cancellation handler runs synchronously). The session does
    /// not wait for the run to wind down: a tool ClairMeta started itself can
    /// keep its output open until it ends, and the session — the tab, the
    /// queue row, a new check — must not wait on that (#40). The run's late
    /// ending is ignored.
    func cancel() {
        guard isRunning else { return }
        task?.cancel()
        task = nil
        markCancelled()
    }

    /// Stops the run and drops every check still waiting: the app is
    /// quitting, and a check started now would outlive it.
    func cancelAll() {
        let dropped = waiting
        waiting = []
        waitingPackages = []
        for check in dropped { check.record(.cancelled) }
        cancel()
    }

    private func markCancelled() {
        runID += 1
        stopTicker()
        phase = .cancelled
        finishedAt = Date()
        let handler = cancelHandler
        cancelHandler = nil
        handler?()
        startNextWaiting()
    }

    /// The first check after an export that is waiting, if any.
    ///
    /// Starting it takes the result before it off the screen, so it goes on
    /// by itself only when that result is kept elsewhere (`finish`), or when
    /// there is none (a cancel). Otherwise it waits for `checkNextWaiting`.
    private func startNextWaiting() {
        guard !isRunning else { return }
        while !waiting.isEmpty {
            let next = waiting.removeFirst()
            waitingPackages = waiting.map(\.packageURL)
            // Being written again: that export asks for its own check, and
            // this one would read half a package.
            if next.isStale() { continue }
            // Removed since: there is nothing to check.
            guard FileManager.default.fileExists(atPath: next.packageURL.path) else {
                next.record(.cancelled)
                continue
            }
            startAfterExport(packageURL: next.packageURL, deep: next.deep, sessionKeys: next.sessionKeys,
                             projectID: next.projectID, isStale: next.isStale,
                             record: next.record, onFinish: next.onFinish)
            return
        }
    }

    /// "Check Now": the operator has seen the result on show and lets the
    /// next waiting check take its place.
    func checkNextWaiting() {
        startNextWaiting()
    }

    /// Another project is open. The result of a check that was asked for
    /// another project — its export, or its imported package — is no longer
    /// what the window is about: back to the empty state. Kept: a run in
    /// progress, which names its package; the result of a package chosen by
    /// hand, which belongs to no project; the same project opened again;
    /// and a report that could not be saved, which exists nowhere else.
    func projectChanged(openProject: UUID?) {
        guard !isRunning, phase != .idle else { return }
        guard let owner = resultOwner, owner != openProject else { return }
        if let report, report.toolError == nil, savedReportURL == nil { return }
        reset()
    }

    /// Back to the empty state.
    func reset() {
        guard !isRunning else { return }
        afterExport = false
        resultOwner = nil
        phase = .idle
        packageURL = nil
        report = nil
        savedReportURL = nil
        saveError = nil
        keysNote = nil
        keysMissing = false
        progress = QCProgress()
    }

    /// Asks for a package folder, then checks it.
    func chooseAndStart(deep: Bool, sessionKeys: [UUID: Data] = [:]) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = String(localized: "Check")
        panel.message = String(localized: "Choose a DCP package folder to check. The QC report is written beside it.")
        guard panel.runModal() == .OK, let dir = panel.url else { return }
        start(packageURL: dir, deep: deep, sessionKeys: sessionKeys)
    }

    /// Where the report goes: beside the package folder, named after it.
    static func reportURL(besidePackageAt packageURL: URL) -> URL {
        packageURL.deletingLastPathComponent()
            .appendingPathComponent("\(packageURL.lastPathComponent)_QC.html")
    }

    // MARK: Keys

    private func resolveKeys(packageURL: URL, sessionKeys: [UUID: Data], askForKeys: Bool) -> [UUID: Data] {
        let needed = QCKeys.requiredKeyIDs(packageURL: packageURL)
        guard !needed.isEmpty else { return [:] }
        var (keys, source) = QCKeys.resolve(needed: needed, session: sessionKeys, packageURL: packageURL)
        if keys.count < needed.count, askForKeys,
           let asked = QCKeys.ask(packageURL: packageURL, needed: needed, have: keys) {
            if asked.count > keys.count { source = String(localized: "the key file you chose") }
            keys = asked
        }
        let missing = needed.count - keys.count
        keysMissing = missing > 0
        if missing == 0 {
            keysNote = String(localized: "Encrypted: all \(needed.count) keys found in \(source ?? "")")
        } else if keys.isEmpty {
            keysNote = String(localized: "Encrypted, no key: the picture and subtitle essence cannot be inspected")
        } else {
            keysNote = String(localized: "Encrypted: \(missing) of \(needed.count) keys missing — what they lock is not inspected")
        }
        return keys
    }

    // MARK: Finish

    private func finish(_ report: DCPValidator.Report, packageURL: URL,
                        onFinish: ((DCPValidator.Report, URL?) -> Void)?) {
        sink?.setStage(.report, .running)
        // A report that could not run says so in `toolError`; writing that
        // beside the DCP would look like a verdict on the package.
        if report.toolError == nil {
            let url = Self.reportURL(besidePackageAt: packageURL)
            do {
                try Data(report.htmlReport().utf8).write(to: url)
                savedReportURL = url
            } catch {
                saveError = error.localizedDescription
            }
        }
        sink?.setStage(.report, .done)
        self.report = report
        cancelHandler = nil
        stopTicker()
        phase = .finished
        finishedAt = Date()
        onFinish?(report, savedReportURL)
        // The next waiting check replaces this result on the screen. It
        // goes on by itself when the result is kept elsewhere: a check after
        // an export has its verdict on its queue row and, once saved, its
        // report beside the package. A check started by hand, a report that
        // could not be written, a check that could not run: those stay on
        // show until the operator moves on (`checkNextWaiting`).
        if afterExport, savedReportURL != nil { startNextWaiting() }
    }

    // MARK: Progress to the screen

    private func startTicker() {
        stopTicker()
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        ticker = timer
    }

    private func stopTicker() {
        tick()
        ticker?.invalidate()
        ticker = nil
    }

    private func tick() {
        guard let sink else { return }
        let snapshot = sink.snapshot
        if snapshot != progress { progress = snapshot }
        if let startedAt {
            var next = estimate
            next.update(elapsed: Date().timeIntervalSince(startedAt), fraction: snapshot.fraction,
                        bytes: snapshot.bytesRead)
            if next != estimate { estimate = next }
        }
    }
}

extension AlphaDCPModel {
    /// The DCP the open project was imported from, when it is still there:
    /// what a QC checks unless told otherwise.
    var importedPackageURL: URL? {
        guard let path = store?.project.sourcePackagePath else { return nil }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue
        else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }
}
