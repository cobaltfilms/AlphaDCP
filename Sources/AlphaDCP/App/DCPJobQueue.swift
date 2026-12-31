import Foundation
import SwiftUI
import AlphaDCPKit
import AlphaSubDCPRead

// MARK: - The authoring job queue
//
// In AlphaSub, DCP authoring borrowed `VideoExportModel`'s queue — it was a
// guest in a system built for video encodes, and it dragged in presets,
// AVAssetWriter and codec plumbing that a mastering app has no use for.
//
// Here the DCP write *is* the job, so the queue is its own small thing. The
// call signature is deliberately identical to `VideoExportModel.enqueueDCP`
// so the authoring panel ports across untouched.
//
// Serial by construction: writing two packages into the same directory at once
// invites a half-written ASSETMAP, and a feature-length encode saturates the
// machine anyway.

@MainActor
final class DCPJobQueue: ObservableObject {

    struct Job: Identifiable {
        let id = UUID()
        var title: String
        var detail: String
        var outputURL: URL
        /// Every package folder this job writes — `outputURL` and, for a
        /// batch of Version Files, the others. What a later export has to
        /// keep clear of while this one has not finished.
        var outputURLs: [URL] = []
        var state: State = .waiting
        var label: String = ""
        var fraction: Double = 0
        /// Post-export validation, shown on the row.
        ///
        /// The verdict used to land only in the authoring panel's QC section,
        /// which sits below the fold of a long form — so a validation that ran,
        /// passed and found two warnings was indistinguishable from one that
        /// never ran. The queue is where the operator is already looking when an
        /// export finishes, so the verdict belongs here too.
        var qc: QC?
        /// The project that was open when the export was queued. The status
        /// bar's QC lights are about the open project's packages only, and
        /// the queue outlives the project: nil (a job queued by something
        /// that knows no project) counts for every project, as before.
        var projectID: UUID?

        enum State: Equatable {
            case waiting
            case running
            /// Cancel was pressed on a running job and the writer has not let
            /// go yet. Its own state, because the writer can only stop between
            /// frames and chunks: for those seconds the job is neither running
            /// nor cancelled, and a bar that kept filling said "running".
            case cancelling
            case finished
            case cancelled
            case failed(String)
        }

        enum QC: Equatable {
            /// Another check was running when the export finished: this one
            /// starts when that one ends.
            case waiting
            case running
            /// `summary` carries ClairMeta's own wording, including note counts.
            case done(valid: Bool, summary: String)
            /// ClairMeta itself failed (not installed, crashed) — a different
            /// thing from a package that failed validation, and saying so is
            /// the difference between "fix your DCP" and "fix your tooling".
            case toolFailed(String)
            /// Stopped by the operator: no verdict, no report (#40).
            case cancelled
        }

        var isTerminal: Bool {
            switch state {
            case .waiting, .running, .cancelling: return false
            case .finished, .cancelled, .failed: return true
            }
        }
    }

    @Published private(set) var jobs: [Job] = []
    @Published var paused = false

    /// Jobs that have not reached a terminal state — what the toolbar counts.
    var activeCount: Int { jobs.filter { !$0.isTerminal }.count }

    private var pending: [(id: UUID, work: Work)] = []
    private var running: Task<Void, Never>?
    private var cancelledIDs: Set<UUID> = []
    /// The running job's cancellation, so `cancel` can reach the writer.
    private var runningCancellation: Cancellation?

    private struct Work {
        let write: @Sendable (@escaping @Sendable (String, Double) -> Void,
                              Cancellation) throws -> [URL]
        let onFinish: (@MainActor ([URL]) -> Void)?
        let cancellation = Cancellation()
    }

    /// What a running job asks to learn it has been cancelled.
    ///
    /// A lock around one flag: the writer reads it from its own thread, per
    /// frame, and the main actor sets it once.
    final class Cancellation: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false

        var isCancelled: Bool {
            lock.lock(); defer { lock.unlock() }
            return cancelled
        }

        func cancel() {
            lock.lock(); cancelled = true; lock.unlock()
        }

        /// For the steps of a job that are its own: throws once cancelled.
        func check() throws {
            if isCancelled { throw CancellationError() }
        }

        // MARK: What this run made
        //
        // A cancelled job leaves nothing behind, and the queue — not the
        // writer — is what knows a job was cancelled: Cancel can land after
        // the last step has returned, when there is nobody left in the write
        // to notice. So the job says which folders are its own, and the queue
        // removes those.
        //
        // "Its own" is decided by the filesystem and not by a check made
        // beforehand: the folder is CREATED here, and creating it fails when
        // anything is already at that path. A folder that was there before
        // with anything in it — an earlier export, the package an operator is
        // correcting, one that another export made a moment ago — is never in
        // this list, so it can never be removed on this job's behalf.
        //
        // One folder that was there before is still the job's to write into:
        // an EMPTY one, which is what the export window lets through without
        // a question (`DCPExportDestination.isOccupied`). Creating it fails,
        // so until this was handled the job wrote into a folder nobody had
        // claimed and a cancel left a partial package in it. Such a folder is
        // taken over rather than created, and the two are kept apart: what the
        // job puts INTO it is the job's, the folder is not. A cancel empties
        // it back to what it held and leaves it where the operator made it —
        // with its name, its tags, its permissions and the Finder window that
        // may be open on it. Nothing that was there before a job is ever
        // removed, and the folder was there before.

        private var created: [URL] = []
        /// Folders that were there, empty, and taken over — with what each
        /// held at that moment (nothing, or the Finder's `.DS_Store`).
        private var adopted: [(folder: URL, kept: Set<String>)] = []

        /// Make the folder this job is about to write into and remember it as
        /// this job's — or take over one that is already there and empty.
        /// False, and nothing remembered, when anything else is there: the
        /// job may still write into it, but the queue will not touch it.
        @discardableResult
        func claimFolder(at url: URL) -> Bool {
            let fm = FileManager.default
            let folder = url.standardizedFileURL
            // The destination itself may not exist yet; it is not the job's
            // output, so it is made the ordinary way and never remembered.
            try? fm.createDirectory(at: folder.deletingLastPathComponent(),
                                    withIntermediateDirectories: true)
            do {
                // Not `withIntermediateDirectories`: that succeeds on a folder
                // that already exists, which is exactly the case to tell apart.
                try fm.createDirectory(at: folder, withIntermediateDirectories: false)
            } catch {
                return adopt(folder)
            }
            lock.lock(); created.append(folder); lock.unlock()
            return true
        }

        /// Take over a folder that exists and holds nothing. Once only: a
        /// folder this run already claimed — made or taken over — has the
        /// run's own files in it by the second asking.
        private func adopt(_ folder: URL) -> Bool {
            lock.lock(); defer { lock.unlock() }
            // By path: the same folder is spelled with a trailing slash once
            // it exists, and two URLs differing in that are not equal.
            guard !created.contains(where: { $0.path == folder.path }),
                  !adopted.contains(where: { $0.folder.path == folder.path }),
                  let kept = DCPExportDestination.emptyFolderLeftovers(at: folder) else {
                return false
            }
            adopted.append((folder, Set(kept)))
            return true
        }

        /// The folders this run created, in the order it created them.
        var createdFolders: [URL] {
            lock.lock(); defer { lock.unlock() }
            return created
        }

        /// The folders this run found empty and took over.
        var adoptedFolders: [URL] {
            lock.lock(); defer { lock.unlock() }
            return adopted.map(\.folder)
        }

        /// Remove what this run made: after a cancel, the folders it created
        /// with everything in them, and everything it put into a folder it
        /// took over (the folder stays, and so does what it held). After a
        /// failure only a created folder still empty — a failed write's
        /// partial package is evidence and stays, but the empty folder made
        /// ahead of a write that never started is nothing at all; a folder
        /// taken over was the operator's and is left as it is.
        func discardCreatedFolders(evenIfNotEmpty: Bool) {
            let fm = FileManager.default
            for folder in createdFolders {
                if evenIfNotEmpty {
                    try? fm.removeItem(at: folder)
                } else {
                    // rmdir(2) refuses a directory with anything in it.
                    _ = folder.withUnsafeFileSystemRepresentation { path in
                        path.map { rmdir($0) }
                    }
                }
            }
            guard evenIfNotEmpty else { return }
            lock.lock(); let takenOver = adopted; lock.unlock()
            for (folder, kept) in takenOver {
                let names = (try? fm.contentsOfDirectory(atPath: folder.path)) ?? []
                for name in names where !kept.contains(name) {
                    try? fm.removeItem(at: folder.appendingPathComponent(name))
                }
            }
        }
    }

    // MARK: Enqueue

    /// Queue a DCP authoring job.
    ///
    /// `write` does the authoring off the main actor and reports
    /// `(label, fraction)`; `onFinish` runs back on the main actor with the
    /// produced package URLs, which is where QC and reveal hang off.
    func enqueueDCP(title: String, detail: String, outputURL: URL,
                    write: @escaping @Sendable (@escaping @Sendable (String, Double) -> Void) throws -> [URL],
                    onFinish: (@MainActor ([URL]) -> Void)? = nil) {
        enqueueDCP(title: title, detail: detail, outputURL: outputURL,
                   cancellableWrite: { report, _ in try write(report) },
                   onFinish: onFinish)
    }

    /// The same, for a job that can be stopped part-way: `cancellableWrite`
    /// is also handed the job's `Cancellation` and is expected to ask it.
    func enqueueDCP(title: String, detail: String, outputURL: URL,
                    outputURLs: [URL]? = nil,
                    projectID: UUID? = nil,
                    cancellableWrite: @escaping @Sendable (@escaping @Sendable (String, Double) -> Void,
                                                           Cancellation) throws -> [URL],
                    onFinish: (@MainActor ([URL]) -> Void)? = nil) {
        var job = Job(title: title, detail: detail, outputURL: outputURL)
        job.outputURLs = outputURLs ?? [outputURL]
        job.projectID = projectID
        jobs.append(job)
        pending.append((job.id, Work(write: cancellableWrite, onFinish: onFinish)))
        pump()
    }

    /// The package folders in `directory` that jobs still waiting or running
    /// are going to write, by name.
    ///
    /// They may not exist yet, so the disk cannot say they are taken: a second
    /// export of the same package, queued behind the first, would be written
    /// into the first one's folder.
    func reservedFolderNames(in directory: URL) -> Set<String> {
        let wanted = directory.standardizedFileURL.path
        var names = Set<String>()
        for job in jobs where !job.isTerminal {
            for url in job.outputURLs
            where url.deletingLastPathComponent().standardizedFileURL.path == wanted {
                names.insert(url.lastPathComponent)
            }
        }
        return names
    }

    // MARK: Control

    func cancel(_ id: UUID) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        switch jobs[index].state {
        case .waiting:
            // A job that has not started yet never will.
            jobs[index].state = .cancelled
            pending.removeAll { $0.id == id }
        case .running:
            // The writer stops at its next frame, chunk or step — soon, not
            // now. Say so at once: the row showed a bar that went on filling,
            // which read as a Cancel button that had done nothing.
            cancelledIDs.insert(id)
            runningCancellation?.cancel()
            jobs[index].state = .cancelling
        case .cancelling, .finished, .cancelled, .failed:
            break
        }
    }

    /// Cancel the running job whose `Cancellation` this is — a Stop that
    /// comes from inside the job (the key-destination question), ending it
    /// as a Cancel from its row would: Cancelled, and its folders removed.
    func cancelRunning(_ cancellation: Cancellation) {
        guard runningCancellation === cancellation,
              let job = jobs.first(where: { $0.state == .running }) else {
            cancellation.cancel()
            return
        }
        cancel(job.id)
    }

    func clearFinished() {
        jobs.removeAll { $0.isTerminal }
    }

    /// Whether a job that is not over writes `url` — waiting, running or
    /// being cancelled. A check of that package would read half of it.
    func isBeingWritten(_ url: URL) -> Bool {
        let path = url.standardizedFileURL.path
        return jobs.contains { job in
            switch job.state {
            case .waiting, .running, .cancelling: break
            case .finished, .cancelled, .failed: return false
            }
            return ([job.outputURL] + job.outputURLs).contains { $0.standardizedFileURL.path == path }
        }
    }

    /// The app is quitting with a job still writing. What a failure leaves
    /// is left — a partial package is evidence — but a package folder made
    /// ahead of a write that never reached it is nothing at all, and it
    /// stayed on the drive under the package's name (2026-12-30, after a
    /// quit ten seconds into an export). `rmdir` only: a folder that holds
    /// anything is not touched.
    func discardEmptyFoldersOfTheRunningJob() {
        runningCancellation?.discardCreatedFolders(evenIfNotEmpty: false)
    }

    /// Record post-export validation against the job that produced `packageURL`.
    ///
    /// Keyed by URL rather than by job id because the QC is kicked off from the
    /// authoring panel's completion handler, which is handed the package it
    /// wrote and not the job that wrote it. Matching the newest such job keeps
    /// re-exports of the same package landing on the row the operator just
    /// watched finish.
    func setQC(_ qc: Job.QC, forPackageAt packageURL: URL) {
        guard let index = jobs.lastIndex(where: {
            Self.samePackage($0.outputURL, packageURL)
        }) else { return }
        jobs[index].qc = qc
    }

    /// Whether two addresses name one package folder. By path, not by URL:
    /// the row keeps the address made when Export was pressed, before the
    /// folder existed (no trailing slash); the writer hands back one that
    /// says "folder" (a trailing slash), and those two are not equal even
    /// standardised. Compared as URLs, the verdict of a check never reached
    /// the row of a package written to a new folder — every ordinary export
    /// (seen 2026-12-30: four rows, two checked, one waiting, none said so).
    static func samePackage(_ a: URL, _ b: URL) -> Bool {
        a.standardizedFileURL.path == b.standardizedFileURL.path
    }

    func setPaused(_ value: Bool) {
        paused = value
        if !value { pump() }
    }

    // MARK: Pump

    private func pump() {
        guard running == nil, !paused, !pending.isEmpty else { return }
        let next = pending.removeFirst()
        guard let index = jobs.firstIndex(where: { $0.id == next.id }) else { return }

        jobs[index].state = .running
        let id = next.id
        let work = next.work
        runningCancellation = work.cancellation

        running = Task { [weak self] in
            // The progress callback fires per frame — a feature is hundreds of
            // thousands of calls — so coalesce to ~10 Hz before touching the
            // main actor. Without this the UI spends all its time in layout.
            let throttle = ProgressThrottle()
            // Said for the whole job, or App Nap moves it to the efficiency
            // cores the moment the window is covered (see ExportActivity).
            let activity = ExportActivity.begin(jobs[index].title)
            defer { ExportActivity.end(activity) }

            let result: Result<[URL], Error>
            do {
                let urls = try await Task.detached(priority: .userInitiated) {
                    try work.write({ label, fraction in
                        guard throttle.admit(label, fraction) else { return }
                        Task { @MainActor [weak self] in
                            self?.report(id: id, label: label, fraction: fraction)
                        }
                    }, work.cancellation)
                }.value
                result = .success(urls)
            } catch {
                result = .failure(error)
            }

            guard let self else { return }
            await self.settle(id: id, result: result, work: work)
        }
    }

    /// The write has returned. Decide — here, on the main actor, in one step
    /// with the state change — whether the job was cancelled, and clear away
    /// what a cancelled or failed job made before the next one starts.
    ///
    /// Cancel is a request, and it races the last step of the write: pressed a
    /// moment before the final file lands, it is recorded while the writer has
    /// nothing left to check, and the write returns a complete package. The
    /// job was shown as Cancelled either way; it also left that package on the
    /// drive, which is not what Cancelled means.
    private func settle(id: UUID, result: Result<[URL], Error>, work: Work) async {
        if cancelledIDs.contains(id) {
            // Decided: `cancel` ignores a job that is already cancelling, so
            // nothing can change the answer while the folders are removed.
            // Off the main actor — a package is large — and before `finish`,
            // because the next job may be writing this same package again.
            let cancellation = work.cancellation
            await Task.detached(priority: .userInitiated) {
                cancellation.discardCreatedFolders(evenIfNotEmpty: true)
            }.value
        } else if case .failure = result {
            // One system call per folder, so it is made here: an `await`
            // between asking "cancelled?" and `finish` would let a Cancel in.
            work.cancellation.discardCreatedFolders(evenIfNotEmpty: false)
        }
        finish(id: id, result: result, onFinish: work.onFinish)
    }

    private func report(id: UUID, label: String, fraction: Double) {
        guard let index = jobs.firstIndex(where: { $0.id == id }),
              jobs[index].state == .running else { return }
        jobs[index].label = label
        jobs[index].fraction = fraction
    }

    private func finish(id: UUID, result: Result<[URL], Error>,
                        onFinish: (@MainActor ([URL]) -> Void)?) {
        running = nil
        runningCancellation = nil
        let wasCancelled = cancelledIDs.contains(id)

        if let index = jobs.firstIndex(where: { $0.id == id }) {
            if cancelledIDs.contains(id), case .failure(let error) = result,
               let leftovers = Self.keyFileLeftovers(error) {
                // Cancelled, but undoing its key files left some behind: the
                // paths are what the operator needs, not the word Cancelled.
                jobs[index].state = .failed(leftovers)
            } else if cancelledIDs.contains(id) {
                jobs[index].state = .cancelled
            } else {
                switch result {
                case .success:
                    jobs[index].state = .finished
                    jobs[index].fraction = 1
                case .failure(let error):
                    jobs[index].state = .failed(error.localizedDescription)
                }
            }
        }
        cancelledIDs.remove(id)

        // Only a job that actually produced a package runs its completion —
        // otherwise a failed write would trigger QC on a directory that is
        // missing or half-written. (This asked `cancelledIDs` AFTER removing
        // the id, so a cancelled job that ran to the end still revealed its
        // package and started QC on it.)
        if case .success(let urls) = result, !wasCancelled {
            onFinish?(urls)
        }
        pump()
    }

    /// What a failed undo of an export's key files left on disk, said by the
    /// error itself (paths included); nil for any other error.
    nonisolated static func keyFileLeftovers(_ error: Error) -> String? {
        guard case DCPKeyBundle.KeyFileError.undoIncomplete = error else { return nil }
        return error.localizedDescription
    }

    /// ~10 Hz coalescer. `@unchecked Sendable` because it is a lock around two
    /// plain values and is only ever touched from the writer's thread.
    /// Internal (not private) so the coalescing rules are unit-testable.
    final class ProgressThrottle: @unchecked Sendable {
        private let lock = NSLock()
        private var lastEmit = Date.distantPast
        private var lastLabel = ""

        func admit(_ label: String, _ fraction: Double) -> Bool {
            lock.lock(); defer { lock.unlock() }
            let now = Date()
            // Always admit a phase change and always admit completion, so the
            // final state is never lost to the throttle.
            if label != lastLabel || fraction >= 1 || now.timeIntervalSince(lastEmit) >= 0.1 {
                lastLabel = label
                lastEmit = now
                return true
            }
            return false
        }
    }
}
