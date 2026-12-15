//
//  AlphaDCPModel+UpdatePackage.swift
//
//  "Update DCP": writing a corrected CPL back into the package it came from,
//  instead of exporting a new one beside it.
//
//  Most corrections after an import — a distributor, a rating, a marker, the
//  luminance the grade was made for — change nothing but XML. A full export
//  copies the essence to change forty characters and, because every export
//  mints new asset ids, hands back a DIFFERENT package that has to be
//  re-delivered rather than corrected.
//

import SwiftUI
import AppKit
import AlphaSubCore
import AlphaSubDCPRead
import AlphaSubDCPWrite
import AlphaSubUI
import AlphaDCPKit

extension AlphaDCPModel {

    /// Whether this project can be written back into the package it was opened
    /// from, and what stands in the way when it cannot.
    var packageUpdateEligibility: DCPPackageUpdater.Eligibility {
        guard let store else {
            return DCPPackageUpdater.eligibility(DCPPackageUpdater.Situation())
        }
        let project = store.project
        let packageURL = project.sourcePackagePath.map { URL(fileURLWithPath: $0) }
        let writable = packageURL.map {
            FileManager.default.isWritableFile(atPath: $0.path)
        } ?? false

        // Essence changes are the thing an update must never attempt: an
        // authored subtitle has no track file yet, and a re-assigned asset
        // points at essence this package does not contain.
        let authored = project.compositions.contains { composition in
            composition.reels.contains { reel in
                reel.subtitle?.isReelEditorSubtitle == true
                    || reel.picture?.packagePath == nil
                    || reel.sound?.packagePath == nil
            }
        }

        return DCPPackageUpdater.eligibility(DCPPackageUpdater.Situation(
            packageURL: packageURL,
            packageIsWritable: writable,
            packageIsSigned: packageIsSigned,
            signerAvailable: (try? DCPSigner.shared()) != nil,
            essenceWouldChange: authored,
            // Never true here, on purpose: a title changed since the import —
            // typed, or corrected by the name check below — is what an
            // update writes. The CPL keeps its Id, its file and its reels;
            // only its ContentTitleText and AnnotationText change.
            cplNameChanged: false,
            reelStructureChanged: false))
    }

    /// True when a CPL in the opened package carries a `<Signature>`.
    ///
    /// Read from disk rather than remembered: the question is what the package
    /// says now, and a project that has been open for an hour is not evidence.
    var packageIsSigned: Bool {
        guard let path = store?.project.sourcePackagePath else { return false }
        let root = URL(fileURLWithPath: path)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        for name in names where name.lowercased().hasSuffix(".xml") {
            guard let text = try? String(contentsOf: root.appendingPathComponent(name),
                                         encoding: .utf8) else { continue }
            if text.contains("<Signature") || text.contains(":Signature") { return true }
        }
        return false
    }

    var canUpdatePackage: Bool {
        store != nil && !isExporting && packageUpdateEligibility.canUpdate
    }

    /// Rewrite the opened package's CPLs from the project, in place.
    func updatePackage() {
        commitPendingEdits()
        guard let store else { return }
        let eligibility = packageUpdateEligibility
        guard eligibility.canUpdate else {
            warn(eligibility.blockers.joined(separator: "\n\n"), duration: 12)
            return
        }
        guard let path = store.project.sourcePackagePath else { return }
        updatePackage(at: URL(fileURLWithPath: path))
    }

    /// The update itself, once the package is known to be one that can be
    /// written back: the names, the confirmation, then the writing.
    func updatePackage(at packageURL: URL) {
        guard let store else { return }

        // The same check as the Export window: a title is not written where
        // it contradicts what it names. The corrections are asked for —
        // editable, and re-read: a contradiction typed back in is asked about
        // again — but nothing is renamed yet. A rename is part of the update,
        // and the update is confirmed below.
        var renames: [UUID: String] = [:]
        var issues = packageUpdateNameIssues
        while !issues.isEmpty {
            guard let answers = packageUpdatePrompts.names(issues) else { return }
            for (id, name) in answers {
                let title = DCPPackageName.flattenedTitle(name)
                if !title.isEmpty { renames[id] = title }
            }
            issues = packageUpdateNameIssues(renaming: renames)
        }
        renames = renames.filter { id, title in store.project.composition(id)?.title != title }

        // Writing into a delivered package is not undoable, so it is confirmed
        // — with the package named, because "are you sure" answers nothing.
        let text = packageUpdateConfirmation(packageURL: packageURL, renaming: renames)
        guard packageUpdatePrompts.confirm(String(localized: "Update “\(packageURL.lastPathComponent)” in place?"),
                                           text) else { return }

        do {
            // Written from the project as it will be named, and the project
            // itself renamed only once the package holds those names: a
            // write that failed left the project renamed and the package
            // not. Cancelled above or failed here, no title has changed.
            let named = renames.isEmpty ? store.project : (projectNamed(renames) ?? store.project)
            let updates = try compositionCPLUpdates(project: named)
            guard !updates.isEmpty else {
                warn(String(localized: "There is nothing to write back — this project holds no composition from that package."), duration: 8)
                return
            }
            let signer = packageIsSigned ? try? DCPSigner.shared() : nil
            let result = try DCPPackageUpdater.update(packageURL: packageURL,
                                                      cpls: updates,
                                                      signer: signer)
            if !renames.isEmpty { useNames(renames) }
            exportWarnings = result.warnings
            let names = result.updated.map(\.lastPathComponent).joined(separator: ", ")
            show(String(localized: "Updated \(packageURL.lastPathComponent): \(names)."), duration: 10)
            settleDirtyStateAfterUpdate()
        } catch {
            warnUntilDismissed(error.localizedDescription)
        }
    }

    /// Said in the confirmation when the project is marked to be encrypted:
    /// the AES badges are about an export, and Update DCP is not one.
    static func updateEncryptionNote(for project: DCPProject) -> String? {
        guard project.packaging.encrypt else { return nil }
        return String(localized: "This project is marked to be encrypted at export, but Update DCP does not encrypt: the package keeps its picture, sound and subtitle files exactly as they are. To deliver it encrypted, use Export DCP… instead.")
    }

    /// Update DCP wrote the compositions — metadata and markers — into the
    /// package, and nothing else. What it wrote is no longer an unsaved edit;
    /// anything else changed since the project was saved or opened (the
    /// encryption choice, the Bin, the naming fields) still is, and quitting
    /// must still ask about it.
    func settleDirtyStateAfterUpdate() {
        guard let project = store?.project else { return }
        guard let baseline = cleanBaseline else { return }
        let next = project.absorbingUpdateDCPScope(into: baseline)
        cleanBaseline = next
        isDirty = project.hasChangesUpdateDCPDoesNotSave(since: next)
    }

    /// What the confirmation says under its question: what an update
    /// rewrites, what it does to a signature and to a project marked for
    /// encryption, the CPL names it is about to change, and — whenever the
    /// folder is not called what the main window calls the package — that
    /// the folder keeps its name.
    func packageUpdateConfirmation(packageURL: URL, renaming renames: [UUID: String] = [:]) -> String {
        guard var project = store?.project else { return "" }
        var text = String(localized: "The composition playlist, the packing list and the asset map are rewritten with this project's metadata and markers. Picture, sound and subtitle files are not touched, and the package keeps its identity.\n\nThis writes over the files in that folder and cannot be undone.")
        if packageIsSigned {
            // Rewriting a signed CPL means signing it again, and the only
            // signer there is to sign with is this Mac's. Said before, not
            // discovered by whoever checks the signature next.
            text += "\n\n" + String(localized: "This package is signed. Its composition playlist and packing list will be signed again with this Mac's signer, which replaces the signature of whoever made it.")
        }
        if let note = Self.updateEncryptionNote(for: project) {
            text += "\n\n" + note
        }
        // The names about to change, as they will be written.
        let renamed = project.compositions.compactMap { composition -> String? in
            guard let title = renames[composition.uuid], title != composition.title else { return nil }
            return "\(composition.title)\n→ \(title)"
        }
        if !renamed.isEmpty {
            text += "\n\n" + String(localized: "These CPL names are rewritten in the package and in this project:")
                + "\n" + renamed.joined(separator: "\n\n")
        }
        // What a name says that the package does not, and that an update
        // does not refuse: said once, here, and written as it is.
        let noticed = packageUpdateNameNotices(renaming: renames).map { issue in
            ([issue.current] + issue.notices.map { "• " + $0.note }).joined(separator: "\n")
        }
        if !noticed.isEmpty {
            text += "\n\n" + String(localized: "Not refused — these names are written as they are:")
                + "\n" + noticed.joined(separator: "\n\n")
        }
        // The folder is a name an update does not give: it rewrites the
        // package where it is. Said here rather than found after, when the
        // folder still has its old name — for a name set in the main window,
        // and just as much for the one that follows a CPL being renamed.
        for index in project.compositions.indices {
            if let title = renames[project.compositions[index].uuid] {
                project.compositions[index].title = title
            }
        }
        let folder = packageURL.lastPathComponent
        if let shown = ExportNaming.packageName(project: project, naming: naming, tracks: namingTracks),
           shown.name != folder {
            let name = shown.name
            text += "\n\n" + (shown.origin == .explicit
                ? String(localized: "The folder keeps its name, “\(folder)”. The package name set in the main window, “\(name)”, is the name Export writes a new package under.")
                : String(localized: "The folder keeps its name, “\(folder)”: Update DCP rewrites the package where it is and never renames it. “\(name)”, the name the main window shows for the package, is the name Export writes a new package under."))
        }
        return text
    }

    /// The CPL titles an update refuses to write: `ExportNameCheck` against
    /// the one fact an update can have made stale — the language of a
    /// subtitle track changed in this app (`refusedAtUpdate`).
    ///
    /// Everything else is a notice (`packageUpdateNameNotices`), said in the
    /// confirmation and never stopping the update: an update changes no
    /// essence, so a raster, a channel count, a frame rate or a standard the
    /// name states otherwise is how the package was delivered; the Metadata
    /// tab's territory or version against the name and a name that states
    /// subtitles over no subtitle track are notices at Export too. Not
    /// OV/VF, which an update cannot change, and not the date: a CPL
    /// corrected in place keeps the day it was made. The correction proposed
    /// is the title with the refused token replaced.
    var packageUpdateNameIssues: [ExportWindowRequests.NameIssue] {
        packageUpdateNameIssues(renaming: [:])
    }

    /// The same, were the CPLs in `renames` given those titles first.
    func packageUpdateNameIssues(renaming renames: [UUID: String]) -> [ExportWindowRequests.NameIssue] {
        packageUpdateNameChecks(renaming: renames).filter(\.blocks)
    }

    /// The CPL titles an update writes as they are although the package says
    /// otherwise, each with its notices.
    func packageUpdateNameNotices(renaming renames: [UUID: String] = [:]) -> [ExportWindowRequests.NameIssue] {
        packageUpdateNameChecks(renaming: renames).filter { !$0.notices.isEmpty }
    }

    /// Every title an update would write that says something the package
    /// does not, refused or only said.
    private func packageUpdateNameChecks(renaming renames: [UUID: String]) -> [ExportWindowRequests.NameIssue] {
        guard let project = store?.project else { return [] }
        let tracks = namingTracks
        return project.compositions.compactMap { composition in
            let facts = ExportWindowRequests.facts(
                for: composition, in: project, tracks: tracks, packageType: nil,
                standard: composition.standard,
                channels: Self.soundChannelCount(of: composition))
            var title = composition.title
            if let renamed = renames[composition.uuid] { title = renamed }
            guard let check = ExportNameCheck.check(title, against: facts,
                                                    refusing: ExportNameCheck.refusedAtUpdate),
                  check.contradicts || !check.notices.isEmpty else { return nil }
            var issue = ExportWindowRequests.NameIssue(
                target: .composition(composition.uuid), current: title,
                corrected: check.corrected, fields: check.fields)
            issue.notices = check.notices
            return issue
        }
    }

    /// One rebuilt CPL per composition, each keeping the Id and reel Ids it was
    /// imported with — that identity is the whole point of updating in place.
    func compositionCPLUpdates(project: DCPProject) throws -> [DCPPackageUpdater.CPLUpdate] {
        var updates: [DCPPackageUpdater.CPLUpdate] = []
        for composition in project.compositions {
            let sound = DCPSoundInputs.probe(composition)
            let request = DCPExportPlanner.updateRequest(
                project: project,
                composition: composition,
                fallbackAspectField: namingAspectField,
                soundChannels: sound.measuredChannels,
                soundSampleRateHz: sound.measuredSampleRateHz)
            let xml = DCPPackageWriter.buildCPL(
                request: request,
                // The CPL's own title as the project holds it — never one
                // derived from the naming fields. A title changed since the
                // import is written: the CPL keeps its Id, so the package's
                // identity is preserved, and `eligibility` does not refuse
                // it (`cplNameChanged` is never set).
                cplName: composition.title,
                cplUUID: composition.uuid,
                subtitleRefs: composition.reels.map(\.subtitle),
                // The export's rule, which the Metadata tab shows.
                subtitleLanguage: DCPSubtitleLanguageList.mainLanguageForUpdate(
                    of: composition, in: project, tracks: store?.allTracks() ?? [:]),
                firstReelDuration: composition.reels.first?.durationEditUnits ?? 0,
                reelUUIDs: composition.reels.map(\.uuid))
            updates.append(DCPPackageUpdater.CPLUpdate(cplID: composition.uuid,
                                                        xml: Data(xml.utf8)))
        }
        return updates
    }
}

// MARK: - What the sound track file holds

extension AlphaDCPModel {

    /// The channel count of the composition's sound track file, read from its
    /// header — the same probe the export panel makes, and the only place the
    /// answer lives. nil when there is no sound or the file cannot be read.
    nonisolated static func soundChannelCount(of composition: DCPComposition) -> Int? {
        DCPSoundInputs.probe(composition).measuredChannels
    }

    /// The same, remembered per sound asset — its id, its file and its
    /// length — until the asset changes. The Export window checks names
    /// against it on every redraw: a header read each time is not free, and
    /// neither was the `stat` this used to make to key the cache, on a
    /// volume that may be a slow share.
    static func cachedSoundChannelCount(of composition: DCPComposition) -> Int? {
        guard let sound = composition.reels.compactMap(\.sound).first(where: { $0.filePath != nil }),
              let path = sound.filePath else { return nil }
        let key = "\(sound.uuid)|\(path)|\(sound.intrinsicDuration)|\(sound.hashB64 ?? "")"
        if let known = channelCountCache[key] { return known }
        let count = soundChannelCount(of: composition)
        channelCountCache[key] = count
        return count
    }
}

@MainActor private var channelCountCache: [String: Int?] = [:]

// MARK: - One answer for the picture areas

extension AlphaDCPModel {

    /// The naming helper's aspect field (`F-137`), for a composition whose own
    /// title states none — see `DCPExportPlanner.resolvedPictureAreas`.
    var namingAspectField: String? {
        let field = naming.aspectRatio.trimmingCharacters(in: .whitespaces)
        return field.isEmpty ? nil : field
    }

    /// The stored and active picture areas of `composition` as the Metadata
    /// tab shows them and as its CPL is written — the one question the player,
    /// the detached windows, the SDI feed and the video export all ask.
    func pictureAreas(for composition: DCPComposition?) -> (stored: CGSize, active: CGSize)? {
        store?.project.pictureAreas(for: composition, fallbackAspectField: namingAspectField)
    }
}

// MARK: - What Update DCP asks

/// The two questions Update DCP asks before it writes, as values: the app
/// asks them in alerts, and a test answers them itself — which is the only
/// way to see that a cancelled update renamed nothing.
struct PackageUpdatePrompts {
    /// The names that contradict the package, each with its correction: the
    /// names to write instead, by composition, or nil to give up.
    var names: @MainActor ([ExportWindowRequests.NameIssue]) -> [UUID: String]?
    /// The confirmation: its question and what is said under it.
    var confirm: @MainActor (_ question: String, _ text: String) -> Bool

    @MainActor static let alerts = PackageUpdatePrompts(
        names: { issues in
            let alert = NSAlert()
            alert.messageText = String(localized: "Some CPL names say something this package does not.")
            alert.informativeText = String(localized: "Each name below is shown with a corrected one, which can be edited. Nothing is renamed until the update is confirmed.")
            let width: CGFloat = 640
            let stack = NSStackView()
            stack.orientation = .vertical
            stack.alignment = .leading
            stack.spacing = 4
            var fields: [(UUID, NSTextField)] = []
            let small = NSFont.monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
            for issue in issues {
                guard case .composition(let id) = issue.target else { continue }
                let current = NSTextField(wrappingLabelWithString: issue.current)
                current.font = small
                current.textColor = .secondaryLabelColor
                current.isSelectable = true
                let note = NSTextField(wrappingLabelWithString: issue.note)
                note.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
                let field = NSTextField(string: issue.corrected)
                field.font = small
                field.lineBreakMode = .byTruncatingMiddle
                for view in [current, note, field] {
                    view.translatesAutoresizingMaskIntoConstraints = false
                    view.widthAnchor.constraint(equalToConstant: width).isActive = true
                    stack.addArrangedSubview(view)
                }
                stack.setCustomSpacing(12, after: field)
                fields.append((id, field))
            }
            stack.setFrameSize(NSSize(width: width, height: stack.fittingSize.height))
            alert.accessoryView = stack
            alert.addButton(withTitle: String(localized: "Update Names"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            alert.alertStyle = .warning
            guard alert.runModal() == .alertFirstButtonReturn else { return nil }
            return Dictionary(uniqueKeysWithValues: fields.map { ($0.0, $0.1.stringValue) })
        },
        confirm: { question, text in
            let alert = NSAlert()
            alert.messageText = question
            alert.informativeText = text
            alert.addButton(withTitle: String(localized: "Update"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            alert.alertStyle = .warning
            return alert.runModal() == .alertFirstButtonReturn
        })
}
