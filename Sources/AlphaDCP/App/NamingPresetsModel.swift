import Foundation
import SwiftUI
import AppKit
import AlphaDCPKit

// MARK: - The naming presets this station uses
//
// Where they are read from and written to — Application Support, or the
// folder chosen in Settings ▸ Metadata, the way the key library's folders are
// chosen in Key Management — and what is shown when that folder cannot be
// reached: the presets last read from it, read-only, said so.
//
// Every read and write runs on a thread of its own, not the cooperative
// pool: a chosen folder may be a share that hangs until its timeout, and a
// task blocked in a file call holds a pool thread all that time. One read
// per folder is in flight at a time; a helper opened meanwhile joins it
// (the pattern of `KeyDestinationProbes`). Until the folder answers, the
// copy kept on this Mac is shown.

@MainActor
final class NamingPresetsModel: ObservableObject {

    static let shared = NamingPresetsModel()

    enum Keys {
        /// The chosen folder's path; absent = this Mac's default folder.
        static let folderPath = "NamingPresets.folderPath"
    }

    enum Status: Equatable {
        /// Read from this Mac's own folder.
        case local
        /// Read from the chosen folder.
        case shared
        /// The chosen folder can't be reached: the presets last read from
        /// it are shown, and nothing can be changed until it is back.
        case unreachable
        /// The folder is there but may not be read or written by this user:
        /// the same, said as what it is.
        case notPermitted
        /// A list could not be read or written.
        case failed(String)
    }

    @Published private(set) var lists: [NamingPresetList: [NamingPreset]] = [:]
    @Published private(set) var status: Status = .local
    /// The folder chosen in Settings; nil = this Mac's default.
    @Published private(set) var chosenFolder: URL?

    /// Each list as it was last read, the base of a merge on write.
    private var readBefore: [NamingPresetList: [NamingPreset]] = [:]
    private let defaults: UserDefaults
    let defaultFolder: URL
    private let io = FolderThreads()

    init(defaults: UserDefaults = .standard, defaultFolder: URL = NamingPresets.defaultFolder) {
        self.defaults = defaults
        self.defaultFolder = defaultFolder
        if let path = defaults.string(forKey: Keys.folderPath), !path.isEmpty {
            chosenFolder = URL(fileURLWithPath: path, isDirectory: true)
        }
    }

    /// Where the presets are read from and written to.
    var folder: URL { chosenFolder ?? defaultFolder }

    /// A copy of the chosen folder's lists on this Mac, read when the folder
    /// can't be reached.
    var cacheFolder: URL { defaultFolder.appendingPathComponent("Shared Folder Copy", isDirectory: true) }

    var isReadOnly: Bool { status == .unreachable || status == .notPermitted }

    func presets(_ list: NamingPresetList) -> [NamingPreset] { lists[list] ?? [] }

    // MARK: Choosing the folder

    /// Read and write the presets in `folder` from now on; nil goes back to
    /// this Mac's folder. The presets already in this Mac's folder stay
    /// there.
    func useFolder(_ folder: URL?) async {
        if let folder {
            defaults.set(folder.path, forKey: Keys.folderPath)
        } else {
            defaults.removeObject(forKey: Keys.folderPath)
        }
        chosenFolder = folder
        await reload()
    }

    // MARK: Reading

    /// Read every list again. The copy on this Mac is shown at once when
    /// nothing is shown yet; the folder's lists replace it when it answers.
    /// A reload asked while one for the same folder is in flight joins it.
    func reload() async {
        let folder = self.folder, cache = cacheFolder, shared = chosenFolder != nil
        let defaultFolder = self.defaultFolder
        if shared, lists.isEmpty {
            // The copy is on this Mac's disk: read here, it does not wait.
            lists = Self.readCopy(cache)
            readBefore = lists
        }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            io.read(folder: folder.path, work: {
                Self.readAll(folder: folder, shared: shared, defaultFolder: defaultFolder, cache: cache)
            }, answer: { [weak self] result in
                // A folder changed while this was read: its answer is not shown.
                if let self, self.folder == folder {
                    self.lists = result.lists
                    self.readBefore = result.lists
                    self.status = result.status
                }
                done.resume()
            })
        }
    }

    nonisolated private static func readCopy(_ cache: URL) -> [NamingPresetList: [NamingPreset]] {
        var lists: [NamingPresetList: [NamingPreset]] = [:]
        for list in NamingPresetList.allCases {
            lists[list] = (try? NamingPresets.read(list, in: cache)) ?? []
        }
        return lists
    }

    nonisolated private static func readAll(folder: URL, shared: Bool, defaultFolder: URL, cache: URL)
        -> (lists: [NamingPresetList: [NamingPreset]], status: Status) {
        if !shared {
            try? FileManager.default.createDirectory(at: defaultFolder, withIntermediateDirectories: true)
        }
        var lists: [NamingPresetList: [NamingPreset]] = [:]
        do {
            for list in NamingPresetList.allCases {
                lists[list] = try NamingPresets.read(list, in: folder)
            }
        } catch let error as NamingPresets.PresetError where shared {
            switch error {
            case .unreachable:
                // The share is away — or only its empty mount point is left
                // (`NamingPresets.isOnMissingVolume`): what was last read
                // from it, read-only, and the copy left as it is.
                return (readCopy(cache), .unreachable)
            case .notPermitted:
                return (readCopy(cache), .notPermitted)
            case .unreadable:
                return (lists, .failed(error.localizedDescription))
            }
        } catch {
            return (lists, .failed(error.localizedDescription))
        }
        if shared {
            try? FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
            for (list, presets) in lists {
                let before = (try? NamingPresets.read(list, in: cache)) ?? []
                _ = try? NamingPresets.write(presets, to: list, in: cache, readBefore: before)
            }
        }
        return (lists, shared ? .shared : .local)
    }

    // MARK: Writing

    /// Make `presets` the list, merged by code with what another station
    /// wrote since `base` was read (`NamingPresets.write`). `base` is the
    /// list the edit started from — the Manage sheet's draft was built from
    /// one list, and a reload meanwhile must not make the draft overwrite
    /// what was read since; by default, the list as last read. False when
    /// nothing was written: the folder is unreachable, or the write failed.
    @discardableResult
    func save(_ presets: [NamingPreset], to list: NamingPresetList,
              base: [NamingPreset]? = nil) async -> Bool {
        guard !isReadOnly else { return false }
        let folder = self.folder, before = base ?? readBefore[list] ?? []
        let outcome = await withCheckedContinuation { (done: CheckedContinuation<Result<[NamingPreset], Error>, Never>) in
            io.write(folder: folder.path) {
                Result { try NamingPresets.write(presets, to: list, in: folder, readBefore: before) }
            } answer: { done.resume(returning: $0) }
        }
        switch outcome {
        case .success(let written):
            lists[list] = written
            readBefore[list] = written
            if chosenFolder != nil { status = .shared }
            return true
        case .failure(let error):
            switch error as? NamingPresets.PresetError {
            case .unreachable? where chosenFolder != nil: status = .unreachable
            case .notPermitted?: status = .notPermitted
            default: status = .failed(error.localizedDescription)
            }
            return false
        }
    }

    /// Add one preset, or replace the one with its code.
    @discardableResult
    func add(_ preset: NamingPreset, to list: NamingPresetList) async -> Bool {
        var presets = self.presets(list)
        let key = { NamingPresets.key($0, caseSensitive: list.codesAreCaseSensitive) }
        if let index = presets.firstIndex(where: { key($0.code) == key(preset.code) }) {
            presets[index] = preset
        } else {
            presets.append(preset)
        }
        return await save(presets, to: list)
    }

    // MARK: Said

    /// One line on where the presets come from.
    var statusText: String {
        let path = (folder.path as NSString).abbreviatingWithTildeInPath
        switch status {
        case .local: return String(localized: "Kept on this Mac")
        case .shared: return String(localized: "Shared through \(path)")
        case .unreachable:
            return String(localized: "The presets folder can't be reached — showing the presets last read from it; they can't be changed until it is back.")
        case .notPermitted:
            return String(localized: "You don't have permission to use the presets folder — showing the presets last read from it; they can't be changed until that is fixed.")
        case .failed(let message): return message
        }
    }
}

// MARK: - One thread per folder

/// File work on threads of their own, with the answer on the main thread.
/// Reads of one folder are joined: one in flight, every caller answered.
/// Writes to one folder go one at a time: on a dead share, Save clicked
/// again waits behind the write in flight instead of starting a thread.
@MainActor
final class FolderThreads {
    private var waiting: [String: [(Any) -> Void]] = [:]
    /// Each folder's writes still to run, after the one in flight.
    private var queued: [String: [() -> Void]] = [:]
    /// Reads started since this was made — for the tests of the rule.
    private(set) var started = 0
    /// Write threads started since this was made — for the tests of the rule.
    private(set) var writesStarted = 0

    /// Run `work` for `folder` unless a read of it is in flight; either way
    /// `answer` gets that read's result.
    func read<Result>(folder: String, work: @escaping @Sendable () -> Result,
                      answer: @escaping @MainActor (Result) -> Void) {
        let wrapped: (Any) -> Void = { answer($0 as! Result) }
        if waiting[folder] != nil {
            waiting[folder]?.append(wrapped)
            return
        }
        waiting[folder] = [wrapped]
        started += 1
        Self.run(work) { [weak self] result in
            let answers = self?.waiting.removeValue(forKey: folder) ?? []
            for answer in answers { answer(result) }
        }
    }

    /// Run `work` for `folder` once the write in flight there, if any, is
    /// done; `answer` on the main thread.
    func write<Result>(folder: String, _ work: @escaping @Sendable () -> Result,
                       answer: @escaping @MainActor (Result) -> Void) {
        let start = { [weak self] in
            guard let self else { return }
            self.writesStarted += 1
            Self.run(work) { [weak self] result in
                answer(result)
                self?.next(folder)
            }
        }
        if queued[folder] != nil {
            queued[folder]?.append(start)
        } else {
            queued[folder] = []
            start()
        }
    }

    private func next(_ folder: String) {
        guard var waitingWrites = queued[folder], !waitingWrites.isEmpty else {
            queued[folder] = nil
            return
        }
        let start = waitingWrites.removeFirst()
        queued[folder] = waitingWrites
        start()
    }

    private static func run<Result>(_ work: @escaping @Sendable () -> Result,
                                    then: @escaping @MainActor (Result) -> Void) {
        let thread = Thread {
            let result = work()
            nonisolated(unsafe) let sent = result
            RunLoop.main.perform(inModes: [.common]) {
                MainActor.assumeIsolated { then(sent) }
            }
        }
        thread.name = "naming-presets-io"
        thread.qualityOfService = .userInitiated
        thread.start()
    }
}
