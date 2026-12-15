import AppKit
import SwiftUI
import AlphaSubDCPRead

// MARK: - The QC run, wherever it was started from
//
// One QC at a time for the whole app: the Quality Control window, the
// Quality Control section of the main window and the QC after an export all
// start it here and all show the same run, with the same progress. Every run
// writes its HTML report beside the package it checked.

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

    /// Checks `packageURL` and writes its report beside it.
    ///
    /// - Parameters:
    ///   - deep: every picture frame and the content of every subtitle track
    ///     file, rather than structure and a sample.
    ///   - sessionKeys: keys already in hand (the open project's).
    ///   - askForKeys: ask for a key file when an encrypted package's keys are
    ///     not found. Off for the QC after an export, whose keys were just
    ///     written beside the package.
    ///   - onFinish: called with the report (not for a cancelled run).
    ///   - onCancel: called once a cancelled run has stopped.
    /// - Returns: false when a check is already running: this one did not start.
    @discardableResult
    func start(packageURL: URL, deep: Bool, sessionKeys: [UUID: Data] = [:],
               askForKeys: Bool = true,
               onFinish: ((DCPValidator.Report, URL?) -> Void)? = nil,
               onCancel: (() -> Void)? = nil) -> Bool {
        guard !isRunning else { return false }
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
    /// - Returns: false when a check is already running: this one did not start
    ///   and the row is left as it was.
    @discardableResult
    func startAfterExport(packageURL: URL, deep: Bool, sessionKeys: [UUID: Data],
                          record: @escaping (DCPJobQueue.Job.QC) -> Void,
                          onFinish: ((DCPValidator.Report, URL?) -> Void)? = nil) -> Bool {
        guard !isRunning else { return false }
        record(.running)
        return start(packageURL: packageURL, deep: deep, sessionKeys: sessionKeys, askForKeys: false,
                     onFinish: { report, saved in
                         record(report.toolError.map { .toolFailed($0) }
                                ?? .done(valid: report.valid, summary: QCWording.sentence(report)))
                         onFinish?(report, saved)
                     },
                     onCancel: { record(.cancelled) })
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

    private func markCancelled() {
        runID += 1
        stopTicker()
        phase = .cancelled
        finishedAt = Date()
        let handler = cancelHandler
        cancelHandler = nil
        handler?()
    }

    /// Back to the empty state (the window's "Check Another").
    func reset() {
        guard !isRunning else { return }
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
