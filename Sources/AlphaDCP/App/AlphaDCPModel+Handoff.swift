//
//  AlphaDCPModel+Handoff.swift
//
//  The AlphaSUB live-editing bridge: opening one subtitle source, a CPL's
//  worth, the whole project or the source package itself in AlphaSUB,
//  watching the hand-off folder and absorbing every save back into the
//  project.
//
//  Split out of AlphaDCPApp.swift, which held the whole model in one body.
//  The stored properties these read and write — `linkedSubtitles`,
//  `handoffFiles`, `handoffWatcher` — stay in the class there: Swift does
//  not allow stored properties in an extension.
//

import SwiftUI
import AppKit
import UniformTypeIdentifiers
import AlphaSubCore
import AlphaSubDCPRead
import AlphaSubDCPWrite
import AlphaSubFormats
import AlphaSubDCPNaming
import AlphaSubDCPPlayback
import AlphaSubVideo
import Combine
import AlphaDCPKit
import AlphaDCPValidation
import AlphaSubUI
import AlphaSubRender

extension AlphaDCPModel {

    // MARK: - Editing a subtitle in AlphaSUB, live
    //
    // The findings strip can tell you spot 19 is thirteen frames long. It
    // cannot fix it — fixing it is a subtitle editor's job, and that is the
    // other application. So a finding leads somewhere: right-click the track,
    // it opens in AlphaSUB with the reference picture attached, and every ⌘S
    // over there lands back here while you work.
    //
    // See `SubtitleHandoff` for why this watches the folder rather than the
    // file.

    var isEditingInAlphaSub: Bool { !linkedSubtitles.isEmpty }

    /// Whether AlphaSUB is installed, so a menu item can lead to the download
    /// instead of failing.
    var alphaSubIsInstalled: Bool {
        NSWorkspace.shared.urlForApplication(
            withBundleIdentifier: SubtitleHandoff.alphaSubBundleID) != nil
    }

    /// Open one subtitle source in AlphaSUB and start taking its corrections.
    func editInAlphaSub(sourceID: UUID) {
        guard let store, let track = store.track(for: sourceID) else {
            show(String(localized: "That subtitle source has no cues loaded to edit."))
            return
        }
        guard let app = NSWorkspace.shared.urlForApplication(
                withBundleIdentifier: SubtitleHandoff.alphaSubBundleID) else {
            show(String(localized: "AlphaSUB is not installed on this Mac."))
            return
        }

        let url: URL
        do {
            // Hand the package over too, so the corrected spots can be
            // checked against the picture. The source's own CPL first: that
            // is the one AlphaSUB will resume playback on.
            url = try SubtitleHandoff.write(
                track: track, sourceID: sourceID,
                compositions: compositionsForHandoff(of: sourceID),
                bindings: handoffBindings(for: [sourceID]),
                referenceMedia: referenceMediaURL)
        } catch {
            show(error.localizedDescription)
            return
        }

        handoffFiles[sourceID] = url
        linkedSubtitles.insert(sourceID)
        store.setHandoffLink(sourceID: sourceID, archive: url)
        // The link is project data: unsaved, a quit severs it with nothing said.
        markDirty()
        startWatchingHandoffs()

        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.open([url], withApplicationAt: app,
                                configuration: configuration) { [weak self] _, error in
            guard let error else { return }
            Task { @MainActor in
                self?.show(String(localized: "Could not open AlphaSUB: \(error.localizedDescription)"))
                self?.stopEditingInAlphaSub(sourceID: sourceID)
            }
        }
        show(String(localized: "Editing “\(track.name)” in AlphaSUB — saves land here automatically."))
    }

    /// The bindings to hand over with the tracks, so AlphaSUB is TOLD which
    /// reel a track's cue times start from instead of inferring it from the
    /// composition's subtitle slots. A source that no longer exists is left
    /// out, which reads as "no opinion" and preserves whatever the track
    /// itself carries.
    private func handoffBindings(for sourceIDs: [UUID]) -> [UUID: DCPSubtitleSource.Binding] {
        guard let store else { return [:] }
        var bindings: [UUID: DCPSubtitleSource.Binding] = [:]
        for id in sourceIDs {
            guard let source = store.project.subtitleSource(id) else { continue }
            bindings[id] = source.binding
        }
        return bindings
    }

    /// The project's compositions, with the one this source belongs to first.
    ///
    /// Order matters: AlphaSUB mirrors the first composition into the singular
    /// `dcp_reel_context` key and resumes playback on it, so handing over a
    /// three-CPL package would otherwise show reel 1 of the wrong version
    /// while you correct the subtitles of another.
    private func compositionsForHandoff(of sourceID: UUID) -> [DCPComposition] {
        guard let store else { return [] }
        let all = store.project.compositions
        guard let source = store.project.subtitleSources.first(where: { $0.id == sourceID })
        else { return all }

        let owning: UUID?
        switch source.binding {
        case .reelLocal(let id, _): owning = id
        case .compositionTime: owning = source.compositionID
        }
        guard let owning, let index = all.firstIndex(where: { $0.uuid == owning })
        else { return all }
        return [all[index]] + all.enumerated().filter { $0.offset != index }.map(\.element)
    }

    /// Open the whole source package in AlphaSUB.
    ///
    /// Distinct from `editInAlphaSub`, and the more dependable of the two: it
    /// hands AlphaSUB the DCP folder and lets AlphaSUB's own import run — the
    /// same path as dragging a package onto its window, so every subtitle
    /// track comes in and picture and sound play. What it does NOT do is link
    /// back: those cues live in AlphaSUB's document, not in a hand-off
    /// archive, so corrections have to be exported and re-imported.
    ///
    /// Both are offered because they answer different questions. "Is this spot
    /// right over this shot?" wants the package. "Fix this and clear the
    /// warning here" wants the round trip.
    func openPackageInAlphaSub() {
        guard let store else { return }
        guard let path = packagePathForOpening(store.project) else {
            show(String(localized: "This project has no source package on disk to open."))
            return
        }
        guard let app = NSWorkspace.shared.urlForApplication(
                withBundleIdentifier: SubtitleHandoff.alphaSubBundleID) else {
            show(String(localized: "AlphaSUB is not installed on this Mac."))
            return
        }

        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.open([URL(fileURLWithPath: path)], withApplicationAt: app,
                                configuration: configuration) { [weak self] _, error in
            guard let error else { return }
            Task { @MainActor in
                self?.show(String(localized: "Could not open AlphaSUB: \(error.localizedDescription)"))
            }
        }
        // Naming the alternative matters more than it looks. AlphaSUB's DCP
        // import produces an UNTITLED document, so ⌘S there asks where to save
        // and writes an AlphaSUB project that nothing reads back — which reads
        // exactly like the round trip being broken. It is not; it is a
        // different door, and the one that comes home is worth pointing at.
        show(String(localized: "Opening the package in AlphaSUB. Edits there are saved as an AlphaSUB project and do NOT come back — use File ▸ Edit All Subtitles in AlphaSUB for a round trip."),
             duration: 10)
    }

    /// Whether there is a package to open, so the menu item can be hidden
    /// rather than offered and then refused.
    var hasPackageToOpenInAlphaSub: Bool {
        guard let store else { return false }
        return packagePathForOpening(store.project) != nil
    }

    /// The DCP folder to hand over: the project's recorded source package if
    /// it is still there, else the folder a composition's picture essence
    /// sits in — an imported package whose project path was never set still
    /// knows where its MXFs are.
    private func packagePathForOpening(_ project: DCPProject) -> String? {
        let fm = FileManager.default
        if let path = project.sourcePackagePath, fm.fileExists(atPath: path) {
            return path
        }
        for composition in project.compositions {
            if let path = composition.packagePath, fm.fileExists(atPath: path) {
                return path
            }
            for reel in composition.reels {
                guard let essence = reel.picture?.filePath ?? reel.sound?.filePath,
                      fm.fileExists(atPath: essence) else { continue }
                let folder = URL(fileURLWithPath: essence).deletingLastPathComponent()
                // Only if it really is a package root — handing AlphaSUB a
                // bare folder of MXFs gets classified as "unknown" and does
                // nothing at all, with no explanation.
                for name in ["ASSETMAP.xml", "ASSETMAP"] where
                    fm.fileExists(atPath: folder.appendingPathComponent(name).path) {
                    return folder.path
                }
            }
        }
        return nil
    }

    /// Every subtitle source of one composition, for the CPL context menu.
    func editCompositionSubtitlesInAlphaSub(compositionUUID: UUID) {
        guard let store else { return }
        let sources = store.project.subtitleSources.filter { source in
            if case .reelLocal(let id, _) = source.binding { return id == compositionUUID }
            return source.compositionID == compositionUUID
        }
        guard !sources.isEmpty else {
            show(String(localized: "That CPL has no subtitle source to edit."))
            return
        }
        let title = store.project.compositions
            .first { $0.uuid == compositionUUID }?.title ?? store.project.title
        editInAlphaSub(sourceIDs: sources.map(\.id), documentName: title,
                       documentID: compositionUUID)
    }

    /// Every subtitle source in the project, in ONE AlphaSUB document.
    ///
    /// This is the whole-package edit that had no way home. Opening the DCP
    /// itself in AlphaSUB shows everything and comes back with nothing —
    /// AlphaSUB saves its own project and AlphaDCP never hears about it — and
    /// handing the sources over one at a time opened a window per reel. The
    /// case that needs it is exactly the one that is hardest to fix in a
    /// single-reel window: a cue that runs past the end of its reel.
    func editAllSubtitlesInAlphaSub() {
        guard let store else { return }
        let ids = store.project.subtitleSources.map(\.id)
        guard !ids.isEmpty else {
            show(String(localized: "This project has no subtitle sources to edit."))
            return
        }
        editInAlphaSub(sourceIDs: ids, documentName: store.project.title,
                       documentID: store.project.id)
    }

    var hasSubtitlesToEditInAlphaSub: Bool {
        !(store?.project.subtitleSources.isEmpty ?? true)
    }

    /// Hand several sources over as one document and take corrections from it.
    ///
    /// Every id points at the SAME archive, which is what makes the existing
    /// read-back loop work unchanged: it asks each source for its own track by
    /// id, and a track that is not in the file is simply skipped.
    func editInAlphaSub(sourceIDs: [UUID], documentName: String, documentID: UUID) {
        guard let store else { return }
        guard let app = NSWorkspace.shared.urlForApplication(
                withBundleIdentifier: SubtitleHandoff.alphaSubBundleID) else {
            show(String(localized: "AlphaSUB is not installed on this Mac."))
            return
        }

        // Nine reels of a French track are nine tracks called "FR" in one
        // document, and the editor has to be able to tell which is which. The
        // name is only a label for the session — `absorbHandoffEdits` keeps
        // the project's own name on the way back.
        let pairs: [(track: Track, sourceID: UUID)] = sourceIDs.compactMap { id in
            guard var track = store.track(for: id), !track.subtitles.isEmpty else { return nil }
            if sourceIDs.count > 1,
               let source = store.project.subtitleSources.first(where: { $0.id == id }),
               case .reelLocal(_, let reelIndex) = source.binding {
                track.name = String(localized: "\(track.name) — reel \(reelIndex + 1)")
            }
            return (track, id)
        }
        guard !pairs.isEmpty else {
            show(String(localized: "None of those subtitle sources have cues loaded to edit."))
            return
        }

        let url = SubtitleHandoff.fileURL(forProject: documentID, name: documentName)
        do {
            // The first source's own CPL leads, because that is the one
            // AlphaSUB resumes playback on; the rest ride along so every reel
            // of the package is available to spot against.
            try SubtitleHandoff.write(tracks: pairs, to: url,
                                      compositions: compositionsForHandoff(of: pairs[0].sourceID),
                                      bindings: handoffBindings(for: pairs.map(\.sourceID)),
                                      referenceMedia: referenceMediaURL)
        } catch {
            show(error.localizedDescription)
            return
        }

        for pair in pairs {
            handoffFiles[pair.sourceID] = url
            linkedSubtitles.insert(pair.sourceID)
            store.setHandoffLink(sourceID: pair.sourceID, archive: url)
        }
        markDirty()
        startWatchingHandoffs()

        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.open([url], withApplicationAt: app,
                                configuration: configuration) { [weak self] _, error in
            Task { @MainActor in
                guard let self else { return }
                if let error {
                    self.show(String(localized: "Could not open AlphaSUB: \(error.localizedDescription)"))
                    for pair in pairs { self.stopEditingInAlphaSub(sourceID: pair.sourceID) }
                } else {
                    self.show(String(localized: "Editing \(pairs.count) subtitle track(s) in AlphaSUB — each save comes back here."))
                }
            }
        }
    }

    /// Stop taking corrections for one source. The archive is left on disk —
    /// someone may still have unsaved work open in AlphaSUB, and deleting the
    /// file under them would lose it.
    func stopEditingInAlphaSub(sourceID: UUID) {
        linkedSubtitles.remove(sourceID)
        handoffFiles[sourceID] = nil
        if store?.project.handoffLinks?[sourceID.uuidString] != nil {
            store?.removeHandoffLink(sourceID: sourceID)
            markDirty()
        }
        if linkedSubtitles.isEmpty { handoffWatcher = nil }
    }

    /// Re-arm the links a project was saved with.
    ///
    /// Called when a project is loaded. Without it, quitting AlphaDCP — or
    /// having it replaced by an update mid-session — left AlphaSUB saving into
    /// an archive nobody was reading, with nothing on screen to say so.
    ///
    /// Corrections made while AlphaDCP was closed are taken too, but only when
    /// the archive is NEWER than the project file: the other way round, the
    /// project holds edits made after the last AlphaSUB save, and absorbing a
    /// stale archive over them would lose work rather than restore it.
    func restoreHandoffLinks() {
        guard let store else { return }
        let links = store.handoffLinks()
        guard !links.isEmpty else { return }
        handoffFiles = links
        linkedSubtitles = Set(links.keys)
        startWatchingHandoffs()

        let projectDate = fileURL.flatMap {
            try? FileManager.default.attributesOfItem(atPath: $0.path)[.modificationDate] as? Date
        } ?? nil
        let fresher = links.values.contains { url in
            guard let archiveDate = try? FileManager.default
                .attributesOfItem(atPath: url.path)[.modificationDate] as? Date else { return false }
            guard let projectDate else { return true }   // imported package: nothing to lose
            return archiveDate > projectDate
        }
        if fresher {
            absorbHandoffEdits()
        } else {
            show(String(localized: "\(links.count) subtitle track(s) still linked to AlphaSUB — saves there come back here."))
        }
    }

    private func startWatchingHandoffs() {
        guard handoffWatcher == nil else { return }
        try? FileManager.default.createDirectory(at: SubtitleHandoff.directory,
                                                 withIntermediateDirectories: true)
        handoffWatcher = DirectoryWatcher(directory: SubtitleHandoff.directory) { [weak self] in
            Task { @MainActor in self?.absorbHandoffEdits() }
        }
        if handoffWatcher == nil {
            show(String(localized: "Corrections made in AlphaSUB will not come back automatically."))
        }
    }

    /// Pull every linked archive back in. Called on any change in the handoff
    /// folder, so it re-reads all of them rather than trying to work out which
    /// file the event was about — there are at most a handful, and guessing
    /// wrong means a correction that never arrives.
    private func absorbHandoffEdits() {
        guard let store else { return }
        var changed: [String] = []
        for (sourceID, url) in handoffFiles {
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            guard var incoming = try? SubtitleHandoff.readBack(from: url, sourceID: sourceID),
                  SubtitleHandoff.isMeaningfullyDifferent(incoming,
                                                          from: store.track(for: sourceID))
            else { continue }
            // The cues come back; the NAME does not, when several sources
            // share one document. A whole-package handoff shows nine tracks at
            // once and they have to be told apart in there, so the names sent
            // over are disambiguated — letting those return would rewrite the
            // project's own source names, and compound on every save.
            if handoffFiles.values.filter({ $0 == url }).count > 1,
               let existing = store.track(for: sourceID) {
                incoming.name = existing.name
            }
            store.updateTrack(incoming)
            changed.append(incoming.name)
        }
        guard !changed.isEmpty else { return }
        markDirty()
        objectWillChange.send()
        show(String(localized: "Updated from AlphaSUB: \(changed.joined(separator: ", "))."))
    }
}
